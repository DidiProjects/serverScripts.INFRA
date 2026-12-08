#!/usr/bin/env bash
# Queue acceptance (roadmap 0.3, 1.2-1.6, 2.1-2.6, 3.1-3.6, 4.1, 9.1-9.2): the queue comes up from deploy/compose.yml with people
# from a test LDAP shaped like authentik's outpost; a person
# not registered in accounting cannot run jobs; once registered, a job runs under that person's
# uid and is recorded by slurmdbd; a job past its memory request is stopped by its cgroup;
# slurmrestd answers only to valid JWTs and runs jobs as the token's person; a session preempts
# an AI batch, which is requeued, and is itself never preempted; a reservation made by the
# operator identity starts a scheduled session on time with the queue full.
#
#   tests/queue/run.sh [slurm-image]
#
# Uses a throwaway EXEC_ROOT and munge key; tears everything down at the end.
set -euo pipefail

image=${1:-serverscripts-slurm:dev}
# The sssd image is built here unless given, so the slurm job of the images workflow can run
# the whole stack.
sssd_image=${SSSD_IMAGE:-}
hub_image=${JUPYTERHUB_IMAGE:-serverscripts-jupyterhub:dev}
devpi_image=${DEVPI_IMAGE:-serverscripts-devpi:dev}
egress_log_image=${EGRESS_LOG_IMAGE:-serverscripts-egress-log:dev}
git_gateway_image=${GIT_GATEWAY_IMAGE:-serverscripts-git-gateway:dev}
storage_gateway_image=${STORAGE_GATEWAY_IMAGE:-serverscripts-storage-gateway:dev}
declare -A ide_images=(
  [jupyter]=${IDE_JUPYTER_IMAGE:-serverscripts-ide-jupyter:dev}
  [rstudio]=${IDE_RSTUDIO_IMAGE:-serverscripts-ide-rstudio:dev}
  [vscode]=${IDE_VSCODE_IMAGE:-serverscripts-ide-vscode:dev}
  [terminal]=${IDE_TERMINAL_IMAGE:-serverscripts-ide-terminal:dev}
)
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
deploy=$(cd "$here/../../deploy" && pwd)
work=$(mktemp -d)
project=exec-test-$$

compose() {
  docker compose -p "$project" -f "$deploy/compose.yml" -f "$here/compose.test.yml"     --env-file "$work/.env" "$@"
}
cleanup() {
  local status=$?
  # Any failure, expected or not, leaves the daemons' own words in the output.
  if [ "$status" -ne 0 ]; then
    compose --profile '*' logs --tail 80 >&2 || true
  fi
  # KEEP=1 leaves the stack up for debugging.
  [ "${KEEP:-0}" = 1 ] && { echo "kept: docker compose -p $project ..."; return; }
  compose --profile '*' down -v --remove-orphans >/dev/null 2>&1 || true
  # Files written by the containers belong to their uids; remove them from a container.
  docker run --rm -v "$work:/w" --entrypoint rm "$image" -rf /w/exec >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/exec/secrets" "$work/exec/images"
# Each IDE image becomes the .sif sessions run, built with the Apptainer in the slurm image.
# One at a time, each tar removed at once: the runner's disk holds every image already.
for ide in "${!ide_images[@]}"; do
  docker save -o "$work/ide.tar" "${ide_images[$ide]}"
  docker run --rm --entrypoint apptainer -v "$work:/w" "$image"     build --force "/w/exec/images/ide-$ide.sif" docker-archive:///w/ide.tar >/dev/null
  rm -f "$work/ide.tar"
done
head -c 1024 /dev/urandom >"$work/exec/secrets/munge.key"
head -c 24 /dev/urandom | base64 >"$work/exec/secrets/mariadb.password"
head -c 32 /dev/urandom >"$work/exec/secrets/jwt_hs256.key"
hmac_hex=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d "[:space:]")
printf %s "$hmac_hex" >"$work/exec/secrets/internal_hmac.key"
head -c 24 /dev/urandom | od -An -tx1 | tr -d "[:space:]" >"$work/exec/secrets/git_gateway.token"
head -c 24 /dev/urandom | od -An -tx1 | tr -d "[:space:]" >"$work/exec/secrets/git_upstream.credential"
printf test-admin >"$work/exec/secrets/ldap_bind.password"
hub_token=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' 
')
printf %s "$hub_token" >"$work/exec/secrets/hub_api.token"
: >"$work/exec/secrets/hub_oidc.secret"
: >"$work/exec/secrets/ldap_outpost.token"
# As on the VM (docs/OPERACAO.md): root:exec-secrets 0440, so a service that cannot read its
# secret fails here too. Written by the runner's user, the files were readable by everyone.
docker run --rm -v "$work/exec/secrets:/s" --entrypoint sh "$image" \
  -c 'chown 0:9990 /s/* && chmod 0440 /s/*'
if [ -z "$sssd_image" ]; then
  sssd_image=serverscripts-sssd:test
  docker buildx build -q --load --build-context shared="$here/../../images/shared" \
    -t "$sssd_image" "$here/../../images/sssd" >/dev/null
fi
cat >"$work/.env" <<EOF
EXEC_ROOT=$work/exec
SLURM_IMAGE=$image
DEVPI_IMAGE=$devpi_image
EGRESS_LOG_IMAGE=$egress_log_image
GIT_GATEWAY_IMAGE=$git_gateway_image
STORAGE_GATEWAY_IMAGE=$storage_gateway_image
SCRIPTS_API_EVENTS_URL=http://scripts-api:8000/internal/slurm/events
EGRESS_EVENTS_URL=http://scripts-api:8000/internal/egress/events
SCRIPTS_API_URL=http://scripts-api:8000
# Required by services this test replaces (scripts-api) or never starts (the real API's database,
# migrations and worker; the edge): Compose interpolates every service, started or not.
SERVERSCRIPTS_API_IMAGE=$hub_image
OPENBAO_ROLE_ID=queue-test
AUTHENTIK_ISSUER=https://auth.invalid/application/o/trem/
AUTHENTIK_URL=https://auth.invalid
LLM_GID=20999
PUBLIC_HOST=scripts.invalid
PUBLIC_PORT=8443
LOCAL_HOST=scripts-local.invalid
LOCAL_ENTRY_ADDR=127.0.0.1
EDGE_IMAGE=$hub_image
PANGOLIN_ENDPOINT=https://pangolin.invalid
PANGOLIN_SITE_ID=queue-test
SSSD_IMAGE=$sssd_image
JUPYTERHUB_IMAGE=$hub_image
HUB_AUTHENTICATOR=null
HUB_JOB_OUTPUT=/tmp/sess-%j.log
NODE_CPUS=2
NODE_MEMORY_MB=1024
LDAP_URI=ldap://ldap-outpost
LDAP_BASE_DN=dc=ldap,dc=goauthentik,dc=io
LDAP_BIND_DN=cn=admin,dc=ldap,dc=goauthentik,dc=io
LDAP_USER_OBJECT_CLASS=posixAccount
LDAP_GROUP_OBJECT_CLASS=groupOfNames
EOF

compose --profile control --profile compute --profile ide --profile egress up -d

# 0. Identity (roadmap 0.3): people and project groups come from LDAP through sssd, in the
# controller and in the node alike.
for svc in slurmctld slurmd; do
  who=""
  for _ in $(seq 1 30); do
    who=$(compose exec -T "$svc" getent passwd ana 2>/dev/null || true)
    [ -n "$who" ] && break
    sleep 1
  done
  [ "$who" = "ana:*:10001:10001:ana:/home/ana:/bin/bash" ] || fail "$svc: ana from LDAP is '$who'"
done
# id -nG exits 1 here: the personal primary group (gid = uid) is not a project group, so it has
# no name in the VM. id prints both and succeeds.
groups=$(compose exec -T slurmd id ana)
grep -q '20001(exec-proj-teste)' <<<"$groups" || fail "ana's project group missing: $groups"
compose exec -T slurmd getent group exec-proj-teste | grep -q ':20001:ana$'   || fail "project group not resolvable by getent"
if compose exec -T slurmd getent passwd intruso >/dev/null; then fail "LDAP entry with a system uid accepted"; fi
if compose exec -T slurmd getent group financeiro >/dev/null; then fail "non-project group leaked into the VM"; fi
[ "$(compose exec -T slurmd getent passwd slurm | cut -d: -f3)" = 990 ] || fail "local slurm user shadowed"
echo "ok: people and project groups from LDAP; system ids and other groups kept out"

# Sessions run in the project folder; these homes only exist for the test's job outputs.
for who in ana bia scripts-svc; do
  compose exec -T slurmd install -d -o "$who" -m 0700 "/home/$who"
done
# Project folders as the platform makes them: root-owned, the project group with setgid, closed to
# everyone else (plan 4). "outro" belongs to nobody in this test.
compose exec -T slurmd install -d -o root -g exec-proj-teste -m 2770 /srv/exec/projects/teste
compose exec -T slurmd install -d -o root -g root -m 2770 /srv/exec/projects/outro

for _ in $(seq 1 90); do
  state=$(compose exec -T slurmctld sinfo -h -o '%T' 2>/dev/null || true)
  [ "$state" = idle ] && break
  sleep 2
done
[ "$state" = idle ] || fail "node not idle (state: ${state:-none})"
echo "ok: node idle"

submit() { # args for sbatch; prints the job id
  local who=${AS:-ana} uid
  # docker exec -u resolves names from /etc/passwd only, not through sssd: pass the uid.
  uid=$(compose exec -T slurmd id -u "$who")
  # From the controller's container: on the node, the session firewall (roadmap 3.1) keeps
  # people away from slurmctld, as it should; in production only the scripts-api submits.
  compose exec -T -u "$uid" -w /tmp slurmctld sbatch --parsable --chdir="/home/$who" "$@"
}
wait_job() { # id -> final state
  local id=$1 st
  for _ in $(seq 1 60); do
    st=$(compose exec -T slurmctld scontrol show job "$id" -o 2>/dev/null | grep -o 'JobState=[A-Z_]*' | cut -d= -f2)
    case "$st" in COMPLETED|FAILED|OUT_OF_MEMORY|CANCELLED|TIMEOUT|NODE_FAIL) echo "$st"; return ;; esac
    sleep 1
  done
  echo "${st:-UNKNOWN}"
}

# 1. Accounting is enforced: without an association the job is refused at submission.
# Checked by the message, so a failure for any other reason does not pass for enforcement.
if refusal=$(submit --mem=64M --wrap true 2>&1); then
  fail "unregistered person could submit a job"
fi
grep -qi "invalid account" <<<"$refusal" || fail "refused for another reason: $refusal"
echo "ok: unregistered person refused ($refusal)"

# What the scripts-api does for each project member (ensure_account): one account per project.
compose exec -T slurmctld sacctmgr -i add account proj-teste Description=test Organization=exec >/dev/null
compose exec -T slurmctld sacctmgr -i add user ana Account=proj-teste >/dev/null

# 2. A job runs as the person who submitted it, and slurmdbd records it.
id=$(submit --mem=64M --output=/home/ana/whoami.out --wrap 'id -un; id -u')
[ "$(wait_job "$id")" = COMPLETED ] || fail "whoami job did not complete"
out=$(compose exec -T slurmd cat /home/ana/whoami.out | tr '\n' ' ')
[ "$out" = "ana 10001 " ] || fail "job ran as '$out', expected 'ana 10001'"
echo "ok: job ran as ana (10001)"

recorded=""
for _ in $(seq 1 30); do
  recorded=$(compose exec -T slurmctld sacct -n -X -P -j "$id" -o User,Account,State 2>/dev/null | head -1)
  [ "$recorded" = "ana|proj-teste|COMPLETED" ] && break
  sleep 2
done
[ "$recorded" = "ana|proj-teste|COMPLETED" ] || fail "sacct shows '$recorded'"
echo "ok: sacct records the job ($recorded)"

# 3. Memory beyond the request is not reachable: tail holds a 300 MB line under --mem=64M.
id=$(submit --mem=64M --output=/home/ana/oom.out \
  --wrap 'head -c 300M /dev/zero | tail >/dev/null')
st=$(wait_job "$id")
case "$st" in OUT_OF_MEMORY|FAILED) ;; *) fail "memory hog ended $st, expected OUT_OF_MEMORY" ;; esac
echo "ok: memory hog stopped ($st)"

# 4. slurmrestd: the scripts-api's path into the queue, as the person, by JWT.
rest() { # method path [body]; prints "<http status> <body>"
  local token=${TOKEN:-}
  compose exec -T slurmctld curl -s -o /tmp/rest.out -w '%{http_code}' -X "$1" \
    -H "X-SLURM-USER-NAME: ${REST_USER:-ana}" ${token:+-H "X-SLURM-USER-TOKEN: $token"} \
    -H 'Content-Type: application/json' ${3:+--data "$3"} "http://slurmrestd:6820$2"
  echo " $(compose exec -T slurmctld cat /tmp/rest.out)"
}
for _ in $(seq 1 30); do
  code=$(rest GET /slurm/v0.0.45/ping/ | cut -d' ' -f1)
  [ "$code" != 000 ] && break
  sleep 1
done

# slurmrestd refuses a request with no token itself (401). A token it cannot judge is passed to
# slurmctld, which verifies the signature; /ping/ then still answers 200 and reports the
# controller as not responding in the body, so the body is what is checked.
answered() { grep -Eq '"responding": *true' <<<"$1"; }

reply=$(rest GET /slurm/v0.0.45/ping/)
[ "${reply%% *}" = 401 ] || fail "ping without a token answered ${reply%% *}, expected 401"

# The scripts-api signs these itself with the same key; scontrol token is the same HS256 JWT.
valid=$(compose exec -T slurmctld scontrol token username=ana lifespan=300 | sed -n 's/^SLURM_JWT=//p')
[ -n "$valid" ] || fail "scontrol token gave no token"
for forged in not.a.token "${valid%?????}AAAAA"; do
  reply=$(TOKEN=$forged rest GET /slurm/v0.0.45/ping/)
  ! answered "$reply" || fail "a forged token reached the controller: $reply"
done
echo "ok: slurmrestd and slurmctld refuse missing, malformed and tampered tokens"

TOKEN=$valid
export TOKEN
reply=$(rest GET /slurm/v0.0.45/ping/)
answered "$reply" || fail "ping with ana's token: $reply"
echo "ok: ping with ana's token"

body='{"job": {"script": "#!/bin/bash\nid -un", "account": "proj-teste",
  "current_working_directory": "/home/ana", "standard_output": "/home/ana/rest.out",
  "environment": ["PATH=/usr/bin:/bin"], "memory_per_node": {"set": true, "number": 64}}}'
reply=$(rest POST /slurm/v0.0.45/job/submit "$body")
[ "${reply%% *}" = 200 ] || fail "REST submit answered: $reply"
id=$(sed -n 's/.*"job_id": *\([0-9]*\).*/\1/p' <<<"$reply" | head -1)
[ -n "$id" ] || fail "no job_id in: $reply"
[ "$(wait_job "$id")" = COMPLETED ] || fail "REST job did not complete"
out=$(compose exec -T slurmd cat /home/ana/rest.out)
[ "$out" = ana ] || fail "REST job ran as '$out', expected ana"
echo "ok: job submitted through slurmrestd ran as ana"

# A waiting session's cores change through slurmrestd with the scripts-api's body (set_cpus). In
# production (2026-12-04) a session asked for 16 cores on the 14-core node and was shrunk to 4 with
# cpus_per_task alone: the job kept MinCPUsNode=16 and 16 cores' memory, and sat in BadConstraints.
node_cpus=$(grep NODE_CPUS "$work/.env" | cut -d= -f2)
per_cpu=$(( $(grep NODE_MEMORY_MB "$work/.env" | cut -d= -f2) / node_cpus ))
big=$(submit --partition=ide --qos=normal --cpus-per-task=$((node_cpus + 2)) --output=/dev/null --wrap true)
# Slurm names it BadConstraints (production, 16 cores on 14) or PartitionConfig (CI, 4 on 2,
# 2026-12-04): either way the job never starts, and the scripts-api ends such a session.
for _ in $(seq 1 30); do
  reason=$(compose exec -T slurmctld squeue -h -j "$big" -o %r)
  case "$reason" in BadConstraints | PartitionConfig) break ;; esac
  sleep 1
done
case "$reason" in
  BadConstraints | PartitionConfig) ;;
  *) fail "a job above the node waits for '$reason', expected BadConstraints or PartitionConfig" ;;
esac
body="{\"cpus_per_task\": 1, \"minimum_cpus\": 1, \"minimum_cpus_per_node\": 1,
  \"memory_per_cpu\": {\"set\": true, \"infinite\": false, \"number\": $per_cpu}}"
reply=$(rest POST "/slurm/v0.0.45/job/$big" "$body")
grep -Eq '"errors": *\[\]' <<<"$reply" || fail "set_cpus answered: $reply"
shown=$(compose exec -T slurmctld scontrol show job "$big" -o)
grep -q 'MinCPUsNode=1 ' <<<"$shown" || fail "the shrunk job keeps its per-node minimum: $shown"
grep -q "mem=${per_cpu}M" <<<"$shown" || fail "the shrunk job keeps its memory: $shown"
[ "$(wait_job "$big")" = COMPLETED ] || fail "the shrunk job did not run"
echo "ok: shrinking a waiting job's cores brings its memory along, and it runs"
unset TOKEN

# 5. Classes (plan 5.7): an AI batch (fundo, llm) holding the whole node gives way to a session
# (normal, ide): after its grace time it goes back to the queue. Saving progress on SIGTERM is the
# batch's own job (roadmap PR 8.1); here it is only reported.
setup=$(compose ps -a --format '{{.Service}} {{.State}} {{.ExitCode}}' | grep '^slurm-setup ' || true)
[ "$setup" = "slurm-setup exited 0" ] || fail "slurm-setup: '$setup'"
# Every start runs it again over the same database (the VM's second start failed on "Already
# existing account ops", 2026-12-02).
compose run --rm --no-deps slurm-setup >/dev/null || fail "slurm-setup failed on a second start"
compose exec -T slurmctld sacctmgr -n -P show qos format=Name,Preempt,GraceTime | grep -qx 'fundo||00:02:00' \
  || fail "QoS fundo is not the preemptable class with a 2-minute grace"
compose exec -T slurmctld sacctmgr -n -P show qos format=Name,Preempt | grep -qx 'normal|fundo' \
  || fail "QoS normal does not preempt fundo"
# Production grace is 2 minutes (accounting.sh); the test does not wait that long.
compose exec -T slurmctld sacctmgr -i modify qos where name=fundo set GraceTime=5 >/dev/null

# shellcheck disable=SC2016  # the script runs in the job, not here
batch=$(submit --partition=llm --qos=fundo --requeue --cpus-per-task="$(grep NODE_CPUS "$work/.env" | cut -d= -f2)" \
  --mem=128M --output=/home/ana/batch.out --open-mode=append \
  --wrap 'trap "echo saved; exit 0" TERM; echo started; for _ in $(seq 600); do sleep 1; done')
for _ in $(seq 1 30); do
  st=$(compose exec -T slurmctld squeue -h -j "$batch" -o %T)
  [ "$st" = RUNNING ] && break
  sleep 1
done
[ "$st" = RUNNING ] || fail "AI batch not running ($st)"

session=$(submit --partition=ide --cpus-per-task=1 --mem=64M --wrap 'sleep 2')
if [ "$(wait_job "$session")" != COMPLETED ]; then
  for j in "$session" "$batch"; do compose exec -T slurmctld scontrol show job "$j" >&2 || true; done
  compose exec -T slurmctld sh -c "grep -iE 'preempt|JobId=$session' /var/log/slurm/slurmctld.log | tail -40" >&2 || true
  fail "session did not run while the batch held the node"
fi

info=$(compose exec -T slurmctld scontrol show job "$batch" -o)
grep -qE 'Restarts=[1-9]' <<<"$info" || fail "AI batch was not requeued: $info"
compose exec -T slurmctld scancel "$batch"
echo "ok: a session preempted the AI batch, which went back to the queue"
if compose exec -T slurmd cat /home/ana/batch.out | grep -q saved; then
  echo "info: the batch script received SIGTERM during the grace time"
else
  echo "info: the batch script did not see SIGTERM; PR 8.1 must make sure its worker gets SIGTERM"
fi

# Sessions are never preempted: a normal session holding the node is not displaced by alta.
first=$(submit --partition=ide --qos=normal --cpus-per-task="$(grep NODE_CPUS "$work/.env" | cut -d= -f2)" \
  --mem=64M --wrap 'sleep 20')
for _ in $(seq 1 30); do
  [ "$(compose exec -T slurmctld squeue -h -j "$first" -o %T)" = RUNNING ] && break
  sleep 1
done
second=$(submit --partition=ide --qos=alta --cpus-per-task=1 --mem=64M --wrap true)
sleep 5
[ "$(compose exec -T slurmctld squeue -h -j "$first" -o %T)" = RUNNING ] || fail "a session was preempted"
[ "$(compose exec -T slurmctld squeue -h -j "$second" -o %T)" = PENDING ] || fail "alta did not wait for the node"
compose exec -T slurmctld scancel "$first" "$second"
echo "ok: an alta session waits instead of preempting a running session"

# A reservation with jobs still ending cannot be deleted; retry until they are gone.
delete_resv() {
  for _ in $(seq 1 30); do
    compose exec -T slurmctld scontrol delete reservation="$1" >/dev/null 2>&1 && return
    sleep 1
  done
  fail "reservation $1 could not be deleted"
}

# 6. Scheduled sessions (plan 5.2): the scripts-api, as its operator identity, reserves cores for
# one person; at the start time the session runs even with the queue full of someone else's work.
compose exec -T slurmctld sacctmgr -i add account proj-bia Description=test Organization=exec >/dev/null
compose exec -T slurmctld sacctmgr -i add user bia Account=proj-bia >/dev/null
compose exec -T slurmctld sacctmgr -n -P show user scripts-api format=User,AdminLevel | grep -qx 'scripts-api|Operator' \
  || fail "operator identity missing"
if AS=scripts-api submit --wrap true >/dev/null 2>&1; then fail "the operator identity could run a job"; fi
echo "ok: operator identity exists and cannot run jobs"

op_token=$(compose exec -T slurmctld scontrol token username=scripts-api lifespan=300 | sed -n 's/^SLURM_JWT=//p')
start=$(( $(date +%s) + 40 ))
resv='{"name": "sess-ana-1", "users": ["ana"], "node_list": "exec-node", "core_count": {"set": true, "number": 1},
  "start_time": {"set": true, "number": '"$start"'}, "duration": {"set": true, "number": 10}}'
reply=$(REST_USER=scripts-api TOKEN=$op_token rest POST /slurm/v0.0.45/reservation "$resv")
[ "${reply%% *}" = 200 ] || fail "reservation through slurmrestd: $reply"
compose exec -T slurmctld scontrol show reservation sess-ana-1 -o | grep -q 'Users=ana' \
  || fail "reservation not created: $reply"
echo "ok: the operator reserved 1 core for ana through slurmrestd"

# bia fills what the reservation leaves: one long job on the free core, one more waiting.
cpus=$(grep NODE_CPUS "$work/.env" | cut -d= -f2)
AS=bia submit --cpus-per-task=1 --mem=64M --time=15 --wrap 'sleep 900' >/dev/null
AS=bia submit --cpus-per-task="$cpus" --mem=64M --time=15 --wrap 'sleep 900' >/dev/null
if AS=bia submit --reservation=sess-ana-1 --mem=64M --wrap true >/dev/null 2>&1; then
  fail "bia could use ana's reservation"
fi
echo "ok: only ana can use her reservation"

session=$(submit --reservation=sess-ana-1 --cpus-per-task=1 --mem=64M --time=5 --wrap 'sleep 5')
started=""
for _ in $(seq 1 90); do
  st=$(compose exec -T slurmctld squeue -h -j "$session" -o %T)
  if [ "$st" = RUNNING ] || [ -z "$st" ]; then started=$(date +%s); break; fi
  sleep 1
done
[ -n "$started" ] || fail "ana's scheduled session did not start ($st)"
[ "$started" -ge "$start" ] && [ "$started" -le $(( start + 20 )) ] \
  || fail "session started at $started, reservation at $start"
echo "ok: the scheduled session started on time ($(( started - start )) s after the reservation) with the queue full"
compose exec -T slurmctld scancel -u bia
compose exec -T slurmctld scancel -u ana
delete_resv sess-ana-1

# Memory comes with cores (decision 12.22): a reservation holds cores, so it holds their memory.
# Neither another person's session nor an AI batch can keep a scheduled session from starting.
reserved_start() { # reservation name, start epoch -> ok when ana's session runs within 20 s
  local name=$1 at=$2 session st
  session=$(submit --reservation="$name" --cpus-per-task=1 --time=5 --wrap 'sleep 5')
  sleep $(( at - $(date +%s) + 15 ))
  st=$(compose exec -T slurmctld sacct -n -X -P -j "$session" -o State | head -1)
  case "$st" in RUNNING|COMPLETED) ;; *) fail "reserved session $name is $st at its start time" ;; esac
}
mem=$(grep NODE_MEMORY_MB "$work/.env" | cut -d= -f2)

start=$(( $(date +%s) + 30 ))
resv='{"name": "sess-ana-2", "users": ["ana"], "node_list": "exec-node", "core_count": {"set": true, "number": 1},
  "start_time": {"set": true, "number": '"$start"'}, "duration": {"set": true, "number": 10}}'
REST_USER=scripts-api TOKEN=$op_token rest POST /slurm/v0.0.45/reservation "$resv" >/dev/null
# bia asks for nearly all the node's memory on one core: she gets the cores that memory comes
# with, or waits, but cannot take the reserved core's share.
AS=bia submit --cpus-per-task=1 --mem=$(( mem - 64 ))M --time=15 --wrap 'sleep 900' >/dev/null 2>&1 || true
reserved_start sess-ana-2 "$start"
compose exec -T slurmctld scancel -u bia >/dev/null 2>&1 || true
compose exec -T slurmctld scancel -u ana >/dev/null 2>&1 || true
delete_resv sess-ana-2
echo "ok: another session cannot take a reserved session's memory"

start=$(( $(date +%s) + 30 ))
resv='{"name": "sess-ana-3", "users": ["ana"], "node_list": "exec-node", "core_count": {"set": true, "number": 1},
  "start_time": {"set": true, "number": '"$start"'}, "duration": {"set": true, "number": 10}}'
REST_USER=scripts-api TOKEN=$op_token rest POST /slurm/v0.0.45/reservation "$resv" >/dev/null
# An AI batch asking for that memory gets the cores it comes with, so it cannot hold it either.
AS=bia submit --partition=llm --qos=fundo --requeue --cpus-per-task=1 --mem=$(( mem - 64 ))M   --wrap 'sleep 900' >/dev/null
reserved_start sess-ana-3 "$start"
compose exec -T slurmctld scancel -u bia >/dev/null 2>&1 || true
compose exec -T slurmctld scancel -u ana >/dev/null 2>&1 || true
delete_resv sess-ana-3
echo "ok: an AI batch cannot hold a reserved session's memory either"

# 7. Sessions through JupyterHub (roadmap 2.1): the scripts-api, with its service token, creates a
# named server (project) for a person; batchspawner submits it to Slurm as that person with the
# requested size. The IDE itself arrives in 2.2, so here the job only has to exist correctly.
hub() { # method path [body]; prints "<http status> <body>"
  compose exec -T slurmctld curl -s -o /tmp/hub.out -w '%{http_code}' -X "$1"     -H "Authorization: token $hub_token" -H 'Content-Type: application/json'     ${3:+--data "$3"} "http://jupyterhub:8081/hub/api$2"
  echo " $(compose exec -T slurmctld cat /tmp/hub.out)"
}
for _ in $(seq 1 60); do
  [ "$(hub GET / | cut -d' ' -f1)" = 200 ] && break
  sleep 2
done
[ "$(hub GET / | cut -d' ' -f1)" = 200 ] || fail "hub API not answering"
reply=$(hub POST /users/ana)
case "${reply%% *}" in 201|409) ;; *) fail "creating ana in the hub: $reply" ;; esac

# Anything that would reach the batch script unchecked is refused before Slurm sees it.
reply=$(hub POST /users/ana/servers/teste '{"ide": "jupyter", "cpus": 1, "hours": 1, "qos": "normal", "account": "proj-teste; touch /tmp/pwned"}')
[ "${reply%% *}" != 201 ] && [ "${reply%% *}" != 202 ] || fail "hub accepted a malformed account: $reply"
hub DELETE /users/ana/servers/teste >/dev/null
[ -z "$(compose exec -T slurmctld squeue -h -u ana -n sess-ana)" ] || fail "a malformed request reached Slurm"
echo "ok: malformed user_options refused before Slurm"

# Until 2.2 puts the IDE in the job, the job ends at once and the hub answers 500 ("batch job
# has disappeared"); what is checked here is the job Slurm received.
reply=$(hub POST /users/ana/servers/teste '{"ide": "jupyter", "cpus": 1, "memory_mb": 4096, "hours": 1, "qos": "normal", "account": "proj-teste"}')
[ "${reply%% *}" != 201 ] && [ "${reply%% *}" != 202 ] || fail "hub accepted a memory option: $reply"
hub DELETE /users/ana/servers/teste >/dev/null
echo "ok: sessions ask for cores; a memory option is refused"
# Another member's earlier session (root stands in for them) left in the shared .ide what Jupyter,
# git and bash make for their owner alone. Every IDE of everyone else must still start: in
# production a 0700 Jupyter runtime folder of the first member killed every other member's server
# (2026-12-03).
compose exec -T slurmd sh -c 'ide=/srv/exec/projects/teste/.ide
  for d in "" /.local /.local/share /.local/share/jupyter /.cache /.cache/git; do
    install -d -o root -g exec-proj-teste -m 2770 "$ide$d"
  done
  install -d -o root -g exec-proj-teste -m 2700 "$ide/.local/share/jupyter/runtime" "$ide/.cache/git/credential"
  install -o root -g exec-proj-teste -m 0600 /dev/null "$ide/.bash_history"'
# Hours as the scripts-api sends them: a float, fractions included.
hub POST /users/ana/servers/teste '{"ide": "jupyter", "cpus": 1, "hours": 1.5, "qos": "normal", "account": "proj-teste"}' >/dev/null
job=""
for _ in $(seq 1 60); do
  job=$(compose exec -T slurmctld sacct -n -X -P -u ana --name=sess-ana -o User,Partition,ReqCPUS,ReqMem,Account,QOS,Timelimit 2>/dev/null | tail -1)
  [ -n "$job" ] && break
  sleep 1
done
# One core carries NODE_MEMORY_MB / NODE_CPUS = 512 MB in this stack.
[ "$job" = "ana|ide|1|512M|proj-teste|normal|01:30:00" ] || fail "hub's job is '$job'"
echo "ok: the hub turned a named server into a Slurm job as ana ($job)"

# 8. The IDE (roadmap 2.2-2.3): JupyterLab starts inside the job through Apptainer, registers with
# the hub, and the hub's proxy reaches it. The check stops at the door: without ana's own login
# the IDE answers 403, which proves it is there without the API ever holding a key to it.
wait_ready() { # ide; fails with the job's and Apptainer's words if the IDE never registers
  local ready=""
  for _ in $(seq 1 90); do
    # ana has only this server, so any ready flag in her model is this one's.
    ready=$(hub GET /users/ana | grep -oE '"ready": *(true|false)' | head -1 | grep -oE '(true|false)$' || true)
    [ "$ready" = true ] && return 0
    sleep 2
  done
  compose exec -T slurmctld sh -c 'squeue -a; sacct -a -X -o JobID,User,State,ExitCode | tail -5' >&2 || true
  compose exec -T slurmd sh -c 'tail -n 40 /tmp/sess-*.log' >&2 || true
  # The same Apptainer call the job makes, as ana on the node, with its errors visible.
  ana_uid=$(compose exec -T slurmd id -u ana)
  compose exec -T -u "$ana_uid" slurmd apptainer exec --containall --cleanenv \
    "/srv/exec/images/ide-$1.sif" sh -c 'id; which jupyterhub-singleuser batchspawner-singleuser' >&2 || true
  fail "ana's $1 session never became ready"
}
# What ana's own browser gets: a token of hers, made by the hub itself (the API never holds one).
ana_token=$(compose exec -T jupyterhub jupyterhub token -f /etc/jupyterhub/jupyterhub_config.py ana 2>/dev/null | tail -1 | tr -d "[:space:]")
[ -n "$ana_token" ] || fail "the hub made no token for ana"
open_ide() { # path marker; the IDE's page through the hub's proxy, with ana's token
  local code=""
  # The first request starts rserver or code-server, which takes a few seconds. Redirects are
  # followed with a cookie jar, like a browser: RStudio's --auth-none still signs in through
  # /auth-sign-in, which sets its cookie and sends back to the page (CI, 2026-11-26: 302).
  for _ in $(seq 1 30); do
    code=$(compose exec -T slurmctld curl -s -L -c /tmp/ide.jar -b /tmp/ide.jar -o /tmp/ide.out \
      -w '%{http_code}' -H "Authorization: token $ana_token" "http://jupyterhub:8000/user/ana/teste$1")
    [ "$code" = 200 ] && compose exec -T slurmctld grep -q "$2" /tmp/ide.out && return 0
    sleep 2
  done
  compose exec -T slurmctld head -c 600 /tmp/ide.out >&2 || true
  fail "ana's IDE at $1 answered $code without '$2'"
}
wait_ready jupyter
code=$(compose exec -T slurmctld curl -s -o /dev/null -w '%{http_code}' http://jupyterhub:8000/user/ana/teste/api/status)
[ "$code" = 403 ] || fail "IDE through the proxy answered $code, expected 403 without ana's login"
who=$(compose exec -T slurmd ps -o user= -C jupyterhub-singleuser 2>/dev/null | head -1 || true)
[ -z "$who" ] || [ "$who" = ana ] || fail "the IDE runs as '$who'"
open_ide /lab JupyterLab
echo "ok: JupyterLab runs in ana's job and answers through the hub's proxy"
# The job's batch script gives the session SHELL (jupyterhub_config.py): JupyterLab's terminal
# starts it, and without it ran /bin/sh, outside /etc/bash.bashrc (production, 2026-12-03).
shell=$(compose exec -T slurmd sh -c 'for p in $(pgrep -f jupyterhub-singleuser); do tr "\0" "\n" </proc/$p/environ | grep "^SHELL="; done' | head -1 || true)
[ "$shell" = SHELL=/bin/bash ] || fail "the session's SHELL is '$shell'"
echo "ok: the session's shell is bash"

# 9. Confinement (roadmap 2.4): from inside the session, as ana, with the job's exact Apptainer
# call. Only the project folder is there, as home; the node, Slurm, munge and Docker are not.
# Captured whole even when it fails, so a refusal inside the session is printed, not swallowed.
inside=$(compose exec -T slurmd runuser -u ana -- sh -c 'umask 0007; apptainer exec --containall --cleanenv \
  --bind /srv/exec/projects/teste:/home/teste --home /srv/exec/projects/teste/.ide:/home/teste/.ide --pwd /home/teste --env EXEC_PROJECT_DIR=/home/teste /srv/exec/images/ide-jupyter.sif sh -s' \
  <"$here/inside_session.sh" 2>&1 || true)
[ "$(tail -1 <<<"$inside")" = confined ] || fail "inside the session: $inside"
echo "ok: the session sees only its project folder; node, Slurm, munge and Docker stay out; its network reaches only the hub's API"
# The IDE's own files (.jupyter, .local, .ipython, .cache...) are in .ide, after a real JupyterLab
# ran: the project's top shows only what the person made (VM, 2026-12-02).
ide_files=$(compose exec -T slurmd find /srv/exec/projects/teste -mindepth 1 -maxdepth 1 -name '.*' ! -name .ide)
[ -z "$ide_files" ] || fail "IDE files at the project's top: $ide_files"
[ -n "$(compose exec -T slurmd find /srv/exec/projects/teste/.ide -mindepth 1 -maxdepth 1 -print -quit)" ] \
  || fail "the IDE wrote nothing in .ide"
echo "ok: the IDE keeps its own files in the project's .ide folder"
if compose exec -T slurmd runuser -u bia -- ls /srv/exec/projects/teste >/dev/null 2>&1; then
  fail "bia, not a member, can read the project folder"
fi
echo "ok: a non-member cannot open the project folder"

# 2.5: the single-user server's download paths are closed in every IDE, the generic /proxy/<port>
# too (it would serve anything started in the terminal). The contents API, which editors read
# files through, stays: what is on screen can always be copied.
no_download() { # ide
  local path code
  for path in /files/criado.txt /nbconvert/html/criado.txt /view/criado.txt /proxy/8081/; do
    code=$(compose exec -T slurmctld curl -s -o /dev/null -w '%{http_code}' \
      -H "Authorization: token $ana_token" "http://jupyterhub:8000/user/ana/teste$path")
    [ "$code" = 403 ] || fail "$1: $path answered $code, expected 403"
  done
  code=$(compose exec -T slurmctld curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: token $ana_token" "http://jupyterhub:8000/user/ana/teste/api/contents/criado.txt")
  [ "$code" = 200 ] || fail "$1: the contents API answered $code with ana's token"
}
no_download jupyter
open_ide /lab docmanager-extension:download
echo "ok: JupyterLab has no download path or command"

# The promise of the product: the session lives on with no browser, for its whole time.
sleep 30
st=$(compose exec -T slurmctld squeue -h -u ana -n sess-ana -o %T)
[ "$st" = RUNNING ] || fail "the session stopped with nobody connected ($st)"
hub GET /users/ana | grep -qE '"ready": *true' || fail "the hub lost the session with nobody connected"
echo "ok: the session keeps running with no browser connected"
stop_session() {
  hub DELETE /users/ana/servers/teste >/dev/null
  for _ in $(seq 1 60); do
    [ -z "$(compose exec -T slurmctld squeue -h -u ana -n sess-ana)" ] && return 0
    sleep 1
  done
  fail "ana's session job outlived its server"
}
stop_session

# 10. RStudio, VS Code and the terminal (roadmap 2.2-2.3, UX-SERVIDOR 4.1): the same path, the IDE
# behind the single-user server.
# Each opens for ana through the hub, its terminal is as confined as JupyterLab's, and the IDE
# listens on no TCP port: sessions share the node's network, and it has no login of its own.
for ide in rstudio:/rstudio/:RStudio vscode:/vscode/:vscode-workbench terminal:/terminal/:ttyd; do
  IFS=: read -r name path marker <<<"$ide"
  hub POST /users/ana/servers/teste "{\"ide\": \"$name\", \"cpus\": 1, \"hours\": 1, \"qos\": \"normal\", \"account\": \"proj-teste\"}" >/dev/null
  wait_ready "$name"
  open_ide "$path" "$marker"
  inside=$(compose exec -T slurmd runuser -u ana -- sh -c "umask 0007; apptainer exec --containall --cleanenv     --bind /srv/exec/projects/teste:/home/teste --home /srv/exec/projects/teste/.ide:/home/teste/.ide --pwd /home/teste --env EXEC_PROJECT_DIR=/home/teste /srv/exec/images/ide-$name.sif sh -s"     <"$here/inside_session.sh" 2>&1 || true)
  [ "$(tail -1 <<<"$inside")" = confined ] || fail "inside the $name session: $inside"
  ports=$(compose exec -T slurmd sh -c 'for p in $(pgrep -f "rserver|code-server|ttyd"); do ls -l /proc/$p/fd 2>/dev/null; done | grep -o "socket:\[[0-9]*\]" | tr -d "socket:[]" | while read -r i; do grep -h " $i " /proc/net/tcp /proc/net/tcp6; done' || true)
  [ -z "$ports" ] || fail "$name listens on the node's network: $ports"
  no_download "$name"
  stop_session
  echo "ok: $name runs in ana's job behind the hub, confined, on no TCP port, no download path"
done

# 11. Job events (roadmap 2.6): slurmctld tells the scripts-api of each start and end at once,
# signed with the internal HMAC key; the stub checks the signature like the API.
job=$(submit --partition=ide --cpus-per-task=1 --wrap 'exit 3')
[ "$(wait_job "$job")" = FAILED ] || fail "event job $job did not end as FAILED"
events=""
for _ in $(seq 1 20); do
  events=$(compose logs --no-log-prefix scripts-api 2>/dev/null | grep "\"job_id\": $job," || true)
  [ "$(wc -l <<<"$events")" -ge 2 ] && break
  sleep 1
done
grep -q "^event ok .*\"event\": \"start\"" <<<"$events" || fail "no signed start event for job $job: $events"
grep -q "^event ok .*\"event\": \"end\".*\"exit_code\": \"3:0\"" <<<"$events" \
  || fail "no signed end event with exit 3:0 for job $job: $events"
! compose logs --no-log-prefix scripts-api 2>/dev/null | grep -q "bad-signature" \
  || fail "an event reached the API with a bad signature"
echo "ok: the API hears of each job's start and end, signed"

# 12. Session notices (roadmap 2.5, decision 12.23): the job writes, from Slurm's view of itself,
# the notice the IDE shows; read here through JupyterLab's /exec/notice, as ana's browser does.
notice() {
  compose exec -T slurmctld curl -s -H "Authorization: token $ana_token" \
    http://jupyterhub:8000/user/ana/teste/exec/notice
}
wait_notice() { # id prefix
  local seen=""
  # session-notice.sh runs every 30 s.
  for _ in $(seq 1 45); do
    seen=$(notice)
    grep -q "\"id\": \"$1" <<<"$seen" && return 0
    sleep 2
  done
  fail "no '$1' notice in the session: $seen"
}
hub POST /users/ana/servers/teste '{"ide": "jupyter", "cpus": 1, "hours": 1, "qos": "normal", "account": "proj-teste"}' >/dev/null
wait_ready jupyter
sess=$(compose exec -T slurmctld squeue -h -u ana -n sess-ana -o %i)
sleep 35
[ "$(notice)" = "{}" ] || fail "a notice with an hour left: $(notice)"
# API 5.2: the session loop leaves the job's CPU time for the inactivity check, as root, where the
# session cannot write.
activity=$(compose exec -T slurmd cat "/srv/exec/activity/$sess.json" 2>&1 || true)
grep -Eq '^\{"cpu_seconds": [0-9]+\.[0-9]{6}, "at": [0-9]+\}$' <<<"$activity" || fail "no CPU sample for the session: $activity"
owner=$(compose exec -T slurmd stat -c %U "/srv/exec/activity/$sess.json")
[ "$owner" = root ] || fail "the CPU sample belongs to $owner"
echo "ok: the session's CPU time is sampled for the API"
# With 20 minutes left, the half-hour notice; Slurm's end time is the only source.
compose exec -T slurmctld scontrol update jobid="$sess" TimeLimit=00:20:00
wait_notice end30-
echo "ok: the session is told 30 minutes before its end"
# The scripts-api, as its operator identity, leaves the inactivity warning in the job's comment.
op_token=$(compose exec -T slurmctld scontrol token username=scripts-api lifespan=300 | sed -n 's/^SLURM_JWT=//p')
reply=$(REST_USER=scripts-api TOKEN=$op_token rest POST "/slurm/v0.0.45/job/$sess" \
  "{\"comment\": \"exec-idle:$(( $(date +%s) + 600 ))\"}")
grep -Eq '"errors": *\[\]' <<<"$reply" || fail "the operator could not set the job's comment: $reply"
wait_notice idle-
echo "ok: the session is told of the inactivity warning the API leaves in the job"
# A limit counts from the start: leave between four and five minutes, whatever has elapsed.
started=$(date -d "$(compose exec -T slurmctld squeue -h -j "$sess" -o %S)" +%s)
compose exec -T slurmctld scontrol update jobid="$sess" TimeLimit=$(( ($(date +%s) - started) / 60 + 5 ))
wait_notice end5-
echo "ok: the last five minutes win over every other notice"
stop_session

# 13. Packages (roadmap 3.2, plan decision 12.24): from inside a session, as ana, pip, R and npm
# get packages through the internal mirrors at pacotes:8080; publishing is refused and the
# mirrors' upstreams are not reachable directly.
inside=$(compose exec -T slurmd runuser -u ana -- sh -c 'umask 0007; apptainer exec --containall --cleanenv \
  --bind /srv/exec/projects/teste:/home/teste --home /srv/exec/projects/teste/.ide:/home/teste/.ide --pwd /home/teste --env EXEC_PROJECT_DIR=/home/teste /srv/exec/images/ide-vscode.sif sh -s' \
  <"$here/inside_packages.sh" 2>&1 || true)
[ "$(tail -1 <<<"$inside")" = packages ] || fail "packages inside the session: $inside"
echo "ok: pip, R and npm install through the mirrors; publishing and direct internet are refused"

# 3.5: the mirrors' records reach the API through egress-log, signed, by origin and never by path:
# the downloads allowed, the publish attempts blocked.
egress_events() { compose logs --no-log-prefix scripts-api 2>/dev/null | grep '^event .*"events":' || true; }
records=""
for _ in $(seq 1 20); do
  records=$(egress_events)
  grep -q '"source":"pkg","destination":"registry.npmjs.org","method":"PUT"' <<<"$records" && break
  sleep 1
done
for origin in pypi.org registry.npmjs.org p3m.dev; do
  grep -q "^event ok .*\"source\":\"pkg\",\"destination\":\"$origin\",\"method\":\"GET\",[^}]*\"decision\":\"allowed\"" <<<"$records" \
    || fail "no signed record of a download from $origin: $records"
done
grep -q '"source":"pkg","destination":"registry.npmjs.org","method":"PUT",[^}]*"decision":"blocked","block_reason":"method"' <<<"$records" \
  || fail "the refused publish was not recorded as blocked: $records"
! grep -q -e '/pypi/' -e '/npm/' -e '/p3m/' <<<"$records" || fail "a mirror record carries a path: $records"
echo "ok: the mirrors' records reach the API, signed, by origin only"

# 14. Internet per project (roadmap 3.4, plan decision 12.24): a session the API opens with
# internet runs in partition ide-net, gets the egress-proxy in its environment, and only its
# job's cgroup reaches the proxy; another job of the same person does not. The proxy logs the
# domain, never the path. Commands run as ana inside each job's cgroup. 3.5: the session names
# its job to the proxy with the token the node gave it, and the proxy's records reach the API with
# that job.
in_job() { # job command...; runs as ana in the cgroup of one of the job's processes
  # Not srun: a step connects its I/O back to srun as the person, which the session firewall
  # refuses (CI: "Slurmd could not connect IO"); root places the command in the job's cgroup.
  compose exec -T slurmd bash -s "$@" <<'IN_JOB'
job=$1
shift
pid=$(scontrol listpids "$job" | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { print $1; exit }')
echo $$ >"/sys/fs/cgroup$(cut -d: -f3- "/proc/$pid/cgroup")/cgroup.procs"
exec setpriv --reuid="$(id -u ana)" --regid="$(id -g ana)" --init-groups "$@"
IN_JOB
}
proxy_code() { # job proxy-url; the proxy's answer to a CONNECT to example.com, 000 if unreachable
  local code
  code=$(in_job "$1" curl -s -o /dev/null -w '%{http_connect}' --max-time 10 -x "$2" \
    https://example.com/exec-path-check 2>"$work/in_job.err" || true)
  echo "${code:-000}"
}
internet_diagnostics() { # what the node had when the check failed
  cat "$work/in_job.err" >&2 || true
  compose exec -T slurmd bash -c 'nft list chain inet exec_sessions internet
    for job in $(squeue -h -o %i); do
      for pid in $(scontrol listpids "$job" | awk "NR > 1 { print \$1 }"); do
        echo "job $job pid $pid: $(cat /proc/$pid/cgroup)"
      done
    done' >&2 || true
  compose logs --tail 20 slurmd >&2 || true
}
hub POST /users/ana/servers/teste '{"ide": "jupyter", "cpus": 1, "hours": 1, "qos": "normal", "account": "proj-teste", "internet": true}' >/dev/null
wait_ready jupyter
net_job=$(compose exec -T slurmctld squeue -h -u ana -n sess-ana -o '%i %P')
[ "${net_job#* }" = ide-net ] || fail "an internet session ran in partition '${net_job#* }'"
net_job=${net_job%% *}
# The API follows a session by batchspawner's job id, which the hub shows only in the server's
# state (scope admin:server_state).
state_job=$(hub GET /users/ana | sed 's/^[0-9]* //' | python3 -c 'import json, sys; print(json.load(sys.stdin)["servers"]["teste"]["state"]["job_id"])')
[ "$state_job" = "$net_job" ] || fail "the hub does not show the API the session's job id ($state_job, job $net_job)"
plain_job=$(submit --partition=ide --cpus-per-task=1 --wrap 'sleep 300')
# The proxy address the session itself got, with its job's token.
proxy=$(compose exec -T slurmd sh -c "tr '\0' '\n' </proc/\$(pgrep -f jupyterhub-singleuser | head -1)/environ" \
  | sed -n 's/^HTTPS_PROXY=//p')
[[ $proxy =~ ^http://job${net_job}:[0-9a-f]{48}@egress-proxy:3128$ ]] \
  || fail "the internet session has no proxy with its job's token in its environment: '${proxy//:*@/:<token>@}'"
code=""
# The node's loop opens the proxy to the job's cgroup within 30 s.
for _ in $(seq 1 12); do
  code=$(proxy_code "$net_job" "$proxy")
  [ "$code" != 000 ] && break
  sleep 5
done
[ "$code" = 200 ] || { internet_diagnostics; fail "the internet session could not go out through the proxy ($code)"; }
[ "$(proxy_code "$net_job" "http://job${net_job}:0000@egress-proxy:3128")" = 407 ] \
  || fail "the egress-proxy took a wrong token"
# The plain job can run commands (it reaches the hub's API), so its 000 below is the firewall,
# even with the other job's valid token.
hub_code=$(in_job "$plain_job" curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://jupyterhub:8081/hub/api || true)
[ "$hub_code" = 200 ] || { internet_diagnostics; fail "could not run a command in the plain job ($hub_code)"; }
[ "$(proxy_code "$plain_job" "$proxy")" = 000 ] || { internet_diagnostics; fail "a job without internet reached the egress-proxy"; }
logged=$(compose logs --no-log-prefix egress-proxy 2>/dev/null)
grep -q "job$net_job .*CONNECT example.com" <<<"$logged" || fail "the egress-proxy did not log the domain"
! grep -q "exec-path-check" <<<"$logged" || fail "the egress-proxy logged a path"
records=""
for _ in $(seq 1 20); do
  records=$(egress_events)
  grep -q '"block_reason":"auth"' <<<"$records" && break
  sleep 1
done
grep -q "^event ok .*\"job_id\":$net_job,\"source\":\"proxy\",\"destination\":\"example.com\",\"method\":\"CONNECT\",[^}]*\"decision\":\"allowed\"" <<<"$records" \
  || fail "no signed record of the session's connection with its job: $records"
grep -q '"job_id":null,"source":"proxy","destination":"example.com","method":"CONNECT",[^}]*"decision":"blocked","block_reason":"auth"' <<<"$records" \
  || fail "the refused token was not recorded as blocked: $records"
! grep -q "exec-path-check" <<<"$records" || fail "a proxy record carries a path"
compose exec -T slurmctld scancel "$plain_job"
stop_session
tokens=""
for _ in $(seq 1 15); do
  tokens=$(compose exec -T slurmd ls -A /run/session-tokens)
  [ -z "$tokens" ] && break
  sleep 1
done
[ -z "$tokens" ] || fail "a job's token outlived it: $tokens"
echo "ok: only the internet session's job reaches the egress-proxy, by its token; its records reach the API with the job, by domain only"

# 15. Package preparation (roadmap 3.6, plan 5.3): the job the scripts-api submits as the person
# before a session installs its list into the project's library, ~/.libs, with the session's
# image and no project data (prep.sh binds only .libs); what fails is reported per package. The
# session then finds it all.
compose exec -T slurmd install -d -o root -g exec-proj-teste -m 2770 /srv/exec/prep-logs/teste
prep_job=$(submit --partition=prep --qos=normal --account=proj-teste --cpus-per-task=2 --time=30 \
  --job-name=prep-teste --output=/srv/exec/prep-logs/teste/s-prep.log \
  --export='ALL,PREP_PROJECT=teste,PREP_SESSION=s-prep,PREP_IDE=vscode,PREP_R=jsonlite bad;name,PREP_PYTHON=six,PREP_NODE=left-pad' \
  --wrap 'exec /usr/local/libexec/exec/prep.sh')
prep_state=""
for _ in $(seq 1 300); do
  prep_state=$(compose exec -T slurmctld scontrol show job "$prep_job" -o 2>/dev/null | grep -o 'JobState=[A-Z_]*' | cut -d= -f2)
  case "$prep_state" in COMPLETED|FAILED|CANCELLED|TIMEOUT|OUT_OF_MEMORY|NODE_FAIL) break ;; esac
  sleep 1
done
prep_log=$(compose exec -T slurmd cat /srv/exec/prep-logs/teste/s-prep.log 2>&1 || true)
[ "$prep_state" = COMPLETED ] || fail "the preparation job ended $prep_state: $prep_log"
status=$(compose exec -T slurmd cat /srv/exec/prep-logs/teste/s-prep.json)
python3 - "$status" <<'PY' || fail "preparation status: $status"
import json, sys
s = json.loads(sys.argv[1])
assert (s["state"], s["total"], s["installed"]) == ("partial", 4, 3), s
assert [(f["runtime"], f["package"], f["reason"]) for f in s["failed"]] == [("r", "bad;name", "invalid name")], s
PY
grep -q '^== r jsonlite' <<<"$prep_log" || fail "the preparation log has no package lines: $prep_log"
# Symlinks (the venv's) always show rwx; only real files and folders count.
others=$(compose exec -T slurmd find /srv/exec/projects/teste/.ide/.libs ! -type l -perm /o=rwx -print -quit)
[ -z "$others" ] || fail "the project's library is open to others: $others"
inside=$(compose exec -T slurmd runuser -u ana -- sh -c 'cd /tmp && apptainer exec --containall --cleanenv \
  --bind /srv/exec/projects/teste:/home/teste --home /srv/exec/projects/teste/.ide:/home/teste/.ide --pwd /home/teste --env EXEC_PROJECT_DIR=/home/teste /srv/exec/images/ide-vscode.sif bash -i -s' \
  <"$here/inside_prep.sh" 2>/dev/null || true)
grep -q '^/home/teste/.ide/.libs/python/.*/six.py$' <<<"$inside" && grep -q '^/home/teste/.ide/.libs/r/' <<<"$inside" \
  && grep -q '^/home/teste/.ide/.libs/node/lib/node_modules/left-pad/package.json$' <<<"$inside" \
  || fail "the session does not find the prepared packages: $inside"
echo "ok: the preparation installs the list into the project's library, closed to others; the session finds it"

# 16. Git: straight to the remote, no git-gateway (decided 2026-12-03). In a session without
# internet no remote is reachable; addresses are not rewritten to a gateway, SSH ones become HTTPS,
# and credentials are cached in memory only.
hub POST /users/ana/servers/teste '{"ide": "vscode", "cpus": 1, "hours": 1, "qos": "normal", "account": "proj-teste"}' >/dev/null
wait_ready vscode
inside=$(compose exec -T slurmd runuser -u ana -- sh -c "umask 0007; apptainer exec --containall --cleanenv   --bind /srv/exec/projects/teste:/home/teste --home /srv/exec/projects/teste/.ide:/home/teste/.ide --pwd /home/teste --env EXEC_PROJECT_DIR=/home/teste   /srv/exec/images/ide-vscode.sif sh -s" <"$here/inside_git.sh" 2>&1 || true)
[ "$(tail -1 <<<"$inside")" = git ] || fail "git inside the session: $inside"
stop_session
echo "ok: git goes straight to the remote, unreachable without internet; SSH addresses become HTTPS; credentials stay in memory"

# 17. Files (roadmap 4.1): the storage-gateway, on its socket as the scripts-api calls it, acts as
# the person from LDAP (through sssd, as the node): ana, a member, makes a folder and uploads a
# file, which lands as hers in the project group; bia, not a member, is refused. Its log carries
# no names.
upload_id=1b4e28ba-2fa1-11d2-883f-0016d3cca427
sha=$(printf 'a,b\n1,2\n' | sha256sum | cut -d' ' -f1)
replies=$(compose exec -T storage-gateway python3 -I /stub/storage_client.py <<EOF
["mkdir", {"project": "teste", "person": "ana", "path": "entrada"}]
["upload_open", {"project": "teste", "person": "ana", "upload_id": "$upload_id"}]
["upload_append", {"project": "teste", "person": "ana", "upload_id": "$upload_id", "offset": 0, "data": "a,b\n1,2\n"}]
["upload_commit", {"project": "teste", "person": "ana", "upload_id": "$upload_id", "dest": "entrada/vendas.csv", "length": 8, "sha256": "$sha"}]
["list", {"project": "teste", "person": "ana", "path": "entrada"}]
["list", {"project": "teste", "person": "bia", "path": ""}]
EOF
)
statuses=$(python3 -c 'import json, sys; print(" ".join(str(json.loads(l)[0]) for l in sys.stdin))' <<<"$replies")
[ "$statuses" = "200 200 200 200 200 403" ] || fail "storage-gateway answered $statuses: $replies"
grep -q '"name": "vendas.csv", "type": "file", "size": 8' <<<"$replies" || fail "the upload is not listed: $replies"
owner=$(compose exec -T slurmd stat -c '%U %G %a' /srv/exec/projects/teste/entrada/vendas.csv)
[ "$owner" = "ana exec-proj-teste 660" ] || fail "the uploaded file is '$owner', expected ana's in the project group"
! compose logs --no-log-prefix storage-gateway 2>/dev/null | grep -q -e vendas -e entrada \
  || fail "the storage-gateway logged a name"
echo "ok: the storage-gateway acts as the person from LDAP; a non-member is refused; no names in its log"

# 18. Encrypted projects (roadmap 4.2): the storage-gateway creates "cifra" with its key and ana
# uploads into it; on disk only ciphertext (no name, no content). A session of the project gets
# it opened by the node's Prolog with the key the API gives for that job, as its home, and
# finds the file; when the session ends the plaintext is closed.
cifra_key=$(python3 -c 'import hashlib, hmac, sys; k = bytes.fromhex(sys.argv[1]); print(hmac.new(k, b"project-key:cifra", hashlib.sha256).hexdigest())' "$hmac_hex")
compose exec -T slurmctld sacctmgr -i add account proj-cifra Description=test Organization=exec >/dev/null
compose exec -T slurmctld sacctmgr -i add user ana Account=proj-cifra >/dev/null
upload_id=7d444840-9dc0-11d1-b245-5ffdce74fad2
replies=$(compose exec -T -e PROJECT_KEY="$cifra_key" storage-gateway python3 -I /stub/storage_client.py <<EOF
["create", {"project": "cifra", "person": "ana"}]
["mkdir", {"project": "cifra", "person": "ana", "path": "contratos"}]
["upload_open", {"project": "cifra", "person": "ana", "upload_id": "$upload_id", "dest": "contratos/acordo.txt", "length": 6}]
["upload_append", {"project": "cifra", "person": "ana", "upload_id": "$upload_id", "offset": 0, "data": "sigilo"}]
["upload_commit", {"project": "cifra", "person": "ana", "upload_id": "$upload_id"}]
EOF
)
statuses=$(python3 -c 'import json, sys; print(" ".join(str(json.loads(l)[0]) for l in sys.stdin))' <<<"$replies")
[ "$statuses" = "200 200 200 200 200" ] || fail "encrypted project through the storage-gateway: $replies"
on_disk=$(compose exec -T slurmd sh -c 'find /srv/exec/projects/cifra; grep -rl sigilo /srv/exec/projects/cifra || true')
! grep -q -e contratos -e acordo -e sigilo <<<"$on_disk" || fail "the encrypted project shows names or content on disk: $on_disk"
hub POST /users/ana/servers/cifra '{"ide": "vscode", "cpus": 1, "hours": 1, "qos": "normal", "account": "proj-cifra"}' >/dev/null
cifra_job=""
for _ in $(seq 1 60); do
  cifra_job=$(compose exec -T slurmctld squeue -h -u ana -t RUNNING -o '%i %a' | awk '$2 == "proj-cifra" { print $1 }')
  [ -n "$cifra_job" ] && compose exec -T slurmd mountpoint -q "/srv/exec/mnt/$cifra_job" && break
  sleep 2
done
[ -n "$cifra_job" ] || fail "the encrypted project's session did not start"
seen=$(compose exec -T slurmd runuser -u ana -- cat "/srv/exec/mnt/$cifra_job/contratos/acordo.txt" 2>&1 || true)
[ "$seen" = sigilo ] || { compose logs --tail 20 slurmd >&2; fail "the session's home does not hold the project's file: $seen"; }
compose logs --no-log-prefix scripts-api 2>/dev/null | grep -q "^key-request ok cifra {\"job_id\": $cifra_job}" \
  || fail "the Prolog did not ask the API for the key of job $cifra_job"
hub DELETE /users/ana/servers/cifra >/dev/null
for _ in $(seq 1 60); do
  [ -z "$(compose exec -T slurmctld squeue -h -j "$cifra_job" 2>/dev/null)" ] && break
  sleep 1
done
sleep 3
if compose exec -T slurmd mountpoint -q "/srv/exec/mnt/$cifra_job"; then
  # What the Epilog left: the mount and its gocryptfs.
  compose exec -T slurmd sh -c "grep ' /srv/exec/mnt' /proc/self/mountinfo; ps -eo pid,ppid,args | grep [g]ocryptfs" >&2 || true
  compose logs --tail 30 slurmd >&2
  fail "the plaintext outlived the session"
fi
echo "ok: encrypted projects: only ciphertext on disk; a session opens its project with the key the API gives for its job"

# 19. Service sessions (plan 5.10, roadmap 9.1-9.2): the scripts-api submits a client's registered
# image as scripts-svc to partition svc; it serves on the port the API chose, with its model
# read-only, and only the scripts-api (relay) and the scripts-worker (health) reach that port: not a
# person's session, not another service, not another container of compute_net.
svc_digest=$(printf '%064d' 0 | tr 0 a)
# As root from a throwaway container: the stack owns EXEC_ROOT ("Permission denied" from the
# runner) and slurmd mounts images and models read-only (CI, 2026-12-06).
docker run --rm --entrypoint sh -v "$work:/w" "$image" -c 'install -d -m 0755 /w/exec/images/services /w/exec/models &&
  printf peso >/w/exec/models/peso.bin && chmod 0644 /w/exec/models/peso.bin'
cat >"$work/svc.def" <<'DEF'
Bootstrap: localimage
From: /w/exec/images/ide-jupyter.sif

%runscript
    mkdir -p /tmp/www && cp /models/peso.bin /tmp/www/ && echo "$MODEL_FILE" >/tmp/www/model_file
    if touch /models/escrita 2>/dev/null; then echo rw >/tmp/www/models; else echo ro >/tmp/www/models; fi
    cd /tmp/www && exec python3 -m http.server "$PORT" --bind "$HOST"
DEF
# Unpacking a local SIF needs user namespaces the runner denies a plain container (CI,
# 2026-12-06); slurmd itself runs privileged.
docker run --rm --privileged --entrypoint apptainer -v "$work:/w" "$image" \
  build --force "/w/exec/images/services/$svc_digest.sif" /w/svc.def >/dev/null
compose exec -T slurmctld sacctmgr -i add account svc-teste Description=test Organization=exec >/dev/null
compose exec -T slurmctld sacctmgr -i add user scripts-svc Account=svc-teste >/dev/null
svc_env="ALL,SERVICE_ID=6f1c2b8e-1d2a-4c3b-9e8f-0a1b2c3d4e5f,SERVICE_IMAGE=$svc_digest,SERVICE_MODELS=peso.bin"

# Anything that would reach Apptainer unchecked stops the job first.
bad=$(AS=scripts-svc submit --partition=svc --qos=normal --account=svc-teste --cpus-per-task=1 --time=5 \
  --export="$svc_env,SERVICE_PORT=8081" /usr/local/libexec/exec/service-run.sh)
[ "$(wait_job "$bad")" = FAILED ] || fail "a service job on port 8081 was not refused"
bad=$(AS=scripts-svc submit --partition=svc --qos=normal --account=svc-teste --cpus-per-task=1 --time=5 \
  --export="$svc_env,SERVICE_PORT=21000,SERVICE_GPUS=x" /usr/local/libexec/exec/service-run.sh)
[ "$(wait_job "$bad")" = FAILED ] || fail "a service job with a bad SERVICE_GPUS was not refused"
# No GPU on the node (NODE_GPUS=0): Slurm knows the GRES and refuses a job that asks for one.
compose exec -T slurmctld grep -qx 'GresTypes=gpu' /etc/slurm/slurm.conf \
  || fail "slurm.conf does not declare the gpu GRES"
if AS=scripts-svc submit --partition=svc --qos=normal --account=svc-teste --cpus-per-task=1 --time=5 \
  --gpus=1 --export="$svc_env,SERVICE_PORT=21000" /usr/local/libexec/exec/service-run.sh 2>/dev/null; then
  fail "a job asking for a GPU was accepted on a node without one"
fi

svc_job=$(AS=scripts-svc submit --partition=svc --qos=normal --account=svc-teste --cpus-per-task=1 --time=60 \
  --export="$svc_env,SERVICE_PORT=21000" /usr/local/libexec/exec/service-run.sh)
svc_show=$(compose exec -T slurmctld scontrol show job "$svc_job" -o)
grep -q ' TimeLimit=01:00:00 ' <<<"$svc_show" && grep -q ' QOS=normal ' <<<"$svc_show" \
  || fail "the service job is not normal with its period as time limit: $svc_show"
from_api() { # path [container] -> body, as the scripts-api (or the scripts-worker) asks
  compose exec -T "${2:-scripts-api}" python3 -c "import sys, urllib.request; print(urllib.request.urlopen('http://exec-node:21000$1', timeout=3).read().decode().strip())" 2>/dev/null
}
seen=""
# The set of callers is filled within 30 s of the job; the image loads in that time too.
for _ in $(seq 1 60); do
  seen=$(from_api /peso.bin || true)
  [ "$seen" = peso ] && break
  sleep 2
done
[ "$seen" = peso ] || { compose logs --tail 20 slurmd >&2; fail "the scripts-api does not reach the service (got '$seen')"; }
[ "$(from_api /models)" = ro ] || fail "the service could write to its model"
[ "$(from_api /model_file)" = peso.bin ] || fail "the service was not told its model as MODEL_FILE"
# The worker marks a session running once its port answers: without it no session became ready
# (2026-12-06). Its address joins the set within 30 s, like the scripts-api's.
seen=""
for _ in $(seq 1 20); do
  seen=$(from_api /peso.bin scripts-worker || true)
  [ "$seen" = peso ] && break
  sleep 2
done
[ "$seen" = peso ] || fail "the scripts-worker does not reach the service (got '$seen')"
echo "ok: a service session serves its image on the API's port, with its model read-only; the worker reaches it too"

for who in ana scripts-svc; do
  if compose exec -T slurmd runuser -u "$who" -- curl -s -m 3 -o /dev/null http://127.0.0.1:21000/peso.bin; then
    fail "$who reaches the service over the node's loopback"
  fi
done
if compose exec -T slurmctld curl -s -m 3 -o /dev/null http://exec-node:21000/peso.bin; then
  fail "a container other than the scripts-api reaches the service"
fi
compose exec -T slurmctld scancel "$svc_job"
[ "$(wait_job "$svc_job")" = CANCELLED ] || fail "the service job outlived its cancel"
echo "ok: only the scripts-api and the scripts-worker reach a service session: not people, other services or other containers"

echo "queue: all checks passed"
