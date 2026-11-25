#!/usr/bin/env bash
# Queue acceptance (roadmap PRs 1.2-1.4): the queue comes up from deploy/compose.yml; a person
# not registered in accounting cannot run jobs; once registered, a job runs under that person's
# uid and is recorded by slurmdbd; a job past its memory request is stopped by its cgroup;
# slurmrestd answers only to valid JWTs and runs jobs as the token's person.
#
#   tests/queue/run.sh [slurm-image]
#
# Uses a throwaway EXEC_ROOT and munge key; tears everything down at the end.
set -euo pipefail

image=${1:-serverscripts-slurm:dev}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
deploy=$(cd "$here/../../deploy" && pwd)
work=$(mktemp -d)
project=exec-test-$$

compose() {
  docker compose -p "$project" -f "$deploy/compose.yml" --env-file "$work/.env" "$@"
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

mkdir -p "$work/exec/secrets"
head -c 1024 /dev/urandom >"$work/exec/secrets/munge.key"
head -c 24 /dev/urandom | base64 >"$work/exec/secrets/mariadb.password"
head -c 32 /dev/urandom >"$work/exec/secrets/jwt_hs256.key"
cat >"$work/.env" <<EOF
EXEC_ROOT=$work/exec
SLURM_IMAGE=$image
NODE_CPUS=2
NODE_MEMORY_MB=1024
EOF

compose --profile control --profile compute up -d

# Until sssd (PR 0.3) brings the authentik people, a local person stands in, on both sides.
for svc in slurmctld slurmd; do
  compose exec -T "$svc" useradd --uid 10001 --create-home --shell /bin/bash ana
done

for _ in $(seq 1 90); do
  state=$(compose exec -T slurmctld sinfo -h -o '%T' 2>/dev/null || true)
  [ "$state" = idle ] && break
  sleep 2
done
[ "$state" = idle ] || fail "node not idle (state: ${state:-none})"
echo "ok: node idle"

submit() { # args for sbatch; prints the job id
  compose exec -T -u ana -w /home/ana slurmd sbatch --parsable "$@"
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
    -H "X-SLURM-USER-NAME: ana" ${token:+-H "X-SLURM-USER-TOKEN: $token"} \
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
unset TOKEN

echo "queue: all checks passed"
