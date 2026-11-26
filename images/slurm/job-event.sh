#!/usr/bin/env bash
# PrologSlurmctld / EpilogSlurmctld: tells the scripts-api that a job started or ended
# (POST /internal/slurm/events, body signed with HMAC-SHA256 in X-Internal-Signature).
#
# Always exits 0: a failing PrologSlurmctld requeues the job, and these events only speed the
# API up; it reconciles with slurmrestd every few seconds anyway. Short timeouts for the same
# reason: slurmctld runs this at every allocation and every end.
# With no URL configured (stacks without the API) it does nothing.
PATH=/usr/bin:/bin

url_file=/etc/slurm/job-events.url
key_file=/etc/slurm/internal_hmac.key
[ -s "$url_file" ] && [ -s "$key_file" ] || exit 0
[[ ${SLURM_JOB_ID:-} =~ ^[0-9]+$ ]] || exit 0

case ${SLURM_SCRIPT_CONTEXT:-} in
  prolog_slurmctld) body="{\"job_id\": $SLURM_JOB_ID, \"event\": \"start\", \"state\": \"RUNNING\", \"exit_code\": null}" ;;
  epilog_slurmctld)
    # <exit>:<signal>; Slurm gives no final state here (the API reads it from slurmrestd).
    code=${SLURM_JOB_EXIT_CODE2:-}
    [[ $code =~ ^[0-9]+:[0-9]+$ ]] || code=""
    body="{\"job_id\": $SLURM_JOB_ID, \"event\": \"end\", \"state\": null, \"exit_code\": ${code:+\"$code\"}${code:-null}}" ;;
  *) exit 0 ;;
esac

# The key reaches openssl on its command line; only slurmctld's own daemons share this
# container's process list.
signature=$(printf %s "$body" | openssl mac -digest SHA256 -macopt "hexkey:$(tr -d '[:space:]' <"$key_file")" HMAC 2>/dev/null) || exit 0
curl -s -o /dev/null --connect-timeout 2 --max-time 5 -X POST \
  -H 'Content-Type: application/json' -H "X-Internal-Signature: sha256=${signature,,}" \
  --data "$body" "$(<"$url_file")" || true
exit 0
