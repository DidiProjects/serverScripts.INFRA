#!/usr/bin/env bash
# Queue acceptance (roadmap PR 1.2): slurmctld and slurmd come up from deploy/compose.yml, a job
# submitted as an unprivileged person runs under that person's uid, and a job that goes past
# its memory request is stopped by its cgroup.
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

for _ in $(seq 1 60); do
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

# 1. A job runs as the person who submitted it.
id=$(submit --mem=64M --output=/home/ana/whoami.out --wrap 'id -un; id -u')
[ "$(wait_job "$id")" = COMPLETED ] || fail "whoami job did not complete"
out=$(compose exec -T slurmd cat /home/ana/whoami.out | tr '\n' ' ')
[ "$out" = "ana 10001 " ] || fail "job ran as '$out', expected 'ana 10001'"
echo "ok: job ran as ana (10001)"

# 2. Memory beyond the request is not reachable: tail holds a 300 MB line under --mem=64M.
id=$(submit --mem=64M --output=/home/ana/oom.out \
  --wrap 'head -c 300M /dev/zero | tail >/dev/null')
st=$(wait_job "$id")
case "$st" in OUT_OF_MEMORY|FAILED) ;; *) fail "memory hog ended $st, expected OUT_OF_MEMORY" ;; esac
echo "ok: memory hog stopped ($st)"

echo "queue: all checks passed"
