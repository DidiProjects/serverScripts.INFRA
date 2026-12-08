#!/usr/bin/env bash
# A service session's job (plan 5.10, roadmap 9.1): what the scripts-api submits as the services'
# account to partition svc, QoS normal, with the session's period as its time limit. Runs the
# client's registered image with Apptainer, serving HTTP on the port the scripts-api chose, with no
# project folder and no network beyond the node's (the session firewall applies to the account's
# uid). The scripts-api checks its health and relays to it; the job ends with the period, or when
# the scripts-api cancels it (idle or ended by the client).
#
# From the job's environment, all checked here (they come from the API, but this runs as a service
# account on the node):
#   SERVICE_ID      the session's id (uuid)
#   SERVICE_IMAGE   the image's sha256 digest (64 hex): /srv/exec/images/services/<digest>.sif,
#                   converted on the VM by infra/service-image.sh, never built here
#   SERVICE_PORT    21000-21999: the services' range, below the ports the node hands out at random
#                   (IDEs and kernels take ephemeral ports, 32768 and up)
#   SERVICE_MODELS  optional, space-separated file names in /srv/exec/models, each bound read-only
#                   at /models/<name>. With exactly one (an option names one model), the image is
#                   told which as MODEL_FILE, over the one it was built with
#   SERVICE_GPUS    optional, 0-8: the GPUs Slurm gave the job (the option's); above 0 the image
#                   gets the node's NVIDIA driver (--nv), limited to those GPUs by Slurm
set -euo pipefail

fail() { echo "service-run: $*" >&2; exit 1; }
[[ ${SERVICE_ID:-} =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || fail "bad SERVICE_ID"
[[ ${SERVICE_IMAGE:-} =~ ^[0-9a-f]{64}$ ]] || fail "bad SERVICE_IMAGE"
[[ ${SERVICE_PORT:-} =~ ^21[0-9]{3}$ ]] || fail "bad SERVICE_PORT"
[[ ${SERVICE_GPUS:-0} =~ ^[0-8]$ ]] || fail "bad SERVICE_GPUS"
image=/srv/exec/images/services/$SERVICE_IMAGE.sif
[ -f "$image" ] || fail "image $SERVICE_IMAGE not on the node"

binds=()
count=0
for model in ${SERVICE_MODELS:-}; do
  [[ $model =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || fail "bad model name"
  [ -f "/srv/exec/models/$model" ] || fail "model $model missing"
  binds+=(--bind "/srv/exec/models/$model:/models/$model:ro")
  count=$((count + 1))
done

# The admin picks the model per option; the image no longer has to be rebuilt to change it.
model_env=""
[ "$count" -ne 1 ] || model_env=",MODEL_FILE=$model"

gpu=()
[ "${SERVICE_GPUS:-0}" -eq 0 ] || gpu=(--nv)

# The image's own runscript (its Docker CMD/ENTRYPOINT) is the service. --containall: no /srv, no
# host /tmp or home; it starts in its own private /tmp.
exec apptainer run --containall --cleanenv --no-home --pwd /tmp "${gpu[@]}" "${binds[@]}" \
  --env "HOST=0.0.0.0,PORT=$SERVICE_PORT,MODELS_DIR=/models,SERVICE_ID=$SERVICE_ID$model_env" \
  "$image"
