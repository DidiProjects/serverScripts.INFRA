#!/usr/bin/env bash
# Puts a version CI published into service. Runs inside the VM, as root; infra/deploy-vm.sh calls
# it from the physical server after each merge to main (docs/OPERACAO.md, section 3):
#
#   sudo infra/deploy.sh api <sha>                 the scripts-api and its worker (migrations first)
#   sudo infra/deploy.sh infra <sha> [ide... | -]  this repository's images, then the IDE images
#                                                  named (all when none, none with -)
#
# Only image tags in deploy/.env change. If the services do not come up healthy, the previous
# tags go back and the script fails (migrations are compatible with the previous version, so the
# old API runs on the new schema). Nothing is built here.
set -euo pipefail

EXEC_ROOT=${EXEC_ROOT:-/srv/exec}
DEPLOY_DIR=${DEPLOY_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../deploy" && pwd)}
REGISTRY=${REGISTRY:-ghcr.io/didiprojects}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-300}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

die() { echo "deploy: $*" >&2; exit 1; }
step() { echo "deploy: $*"; }
dc() { docker compose --project-directory "$DEPLOY_DIR" "$@"; }

[ "$(id -u)" -eq 0 ] || die "run as root"
component=${1:-}
sha=${2:-}
usage() { die "usage: deploy.sh api <sha> | deploy.sh infra <sha> [ide... | -]  (sha: 40 characters)"; }
case "$component" in api | infra) ;; *) usage ;; esac
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || usage
# The IDE images to convert, infra only: deploy-vm.sh names the ones that changed since the version
# in service; "-" means none (a merge that touched no IDE image skips minutes of conversion).
ides=("${@:3}")
[ "$component" = infra ] || [ ${#ides[@]} -eq 0 ] || usage
if [ "${ides[*]}" = - ]; then
  ides=()
  convert=false
else
  convert=true
  for ide in "${ides[@]}"; do
    case "$ide" in jupyter | rstudio | vscode | terminal) ;; *) usage ;; esac
  done
fi

env_file="$DEPLOY_DIR/.env"
[ -f "$env_file" ] || die "no $env_file"
# After a reboot the data disk waits for its passphrase: a deploy cannot (and must not) open it.
mountpoint -q "$EXEC_ROOT" || die "$EXEC_ROOT is not mounted: someone has to run infra/unlock.sh first"
systemctl is-active -q docker || die "docker is not running: someone has to run infra/unlock.sh first"

# One deploy at a time: the API's and this repository's CI can finish together.
exec 9>/run/exec-deploy.lock
flock -w 3600 9 || die "another deploy held the lock for an hour"

backup=$(mktemp)
cp -p "$env_file" "$backup"
trap 'rm -f "$backup"' EXIT

set_value() { # KEY VALUE: the line must exist already (a typo must not add a new one)
  grep -q "^$1=" "$env_file" || die "no $1 in $env_file"
  local next
  next=$(awk -v key="$1" -v value="$2" 'index($0, key "=") == 1 { print key "=" value; next } { print }' "$env_file")
  # Written in place, so the file keeps its owner and mode.
  printf '%s\n' "$next" >"$env_file"
}

# Only the images whose tag changed are pulled: everything else in the stack is already on the VM,
# and every extra pull is one more chance for the VM's network to drop a connection (the first
# automatic deploy, 2026-12-02, failed pulling the API image an infra deploy had not changed).
images=()
pull() { # the VM's network drops some connections (first install, 2026-12-02): retry a few times
  local image attempt
  for image in "${images[@]}"; do
    for attempt in 1 2 3 4 5 6; do
      docker pull -q "$image" >/dev/null && continue 2
      step "pull of $image failed (attempt $attempt), retrying"
      sleep $((attempt * 5))
    done
    return 1
  done
}

healthy() { # every given service (all when none) running and not unhealthy; one-shots exited 0
  local deadline=$((SECONDS + HEALTH_TIMEOUT)) bad
  while :; do
    bad=$(dc ps -a --format '{{.Service}} {{.State}} {{if .Health}}{{.Health}}{{else}}-{{end}} {{.ExitCode}}' "$@" |
      awk '$1 == "scripts-migrate" || $1 == "slurm-setup" { if (!($2 == "exited" && $4 == 0) && $2 != "running") print $1 ": " $2 " (exit " $4 ")"; next }
           $2 != "running" || $3 == "unhealthy" || $3 == "starting" { print $1 ": " $2 " " $3 }')
    [ -z "$bad" ] && return 0
    [ "$SECONDS" -ge "$deadline" ] && { echo "$bad" >&2; return 1; }
    sleep 5
  done
}

rollback() {
  step "rolling back to the previous tags"
  cp -p "$backup" "$env_file"
  dc up -d "$@" || true
  die "$component $sha did not come up healthy; the previous version is back"
}

case "$component" in
  api)
    services=(scripts-api scripts-worker)
    images=("$REGISTRY/serverscripts.api:$sha")
    set_value SERVERSCRIPTS_API_IMAGE "${images[0]}"
    ;;
  infra)
    services=()
    for name in sssd jupyterhub slurm devpi egress-log git-gateway storage-gateway; do
      key=$(tr 'a-z-' 'A-Z_' <<<"$name")_IMAGE
      images+=("$REGISTRY/serverscripts-$name:$sha")
      set_value "$key" "${images[-1]}"
    done
    images+=("$REGISTRY/serverscripts-caddy:$sha")
    set_value EDGE_IMAGE "${images[-1]}"
    ;;
esac

step "$component: pulling $sha"
pull || { cp -p "$backup" "$env_file"; die "cannot pull $component $sha; nothing changed"; }
step "$component: starting"
# scripts-api and scripts-worker wait for scripts-migrate (depends_on: completed successfully).
dc up -d "${services[@]}" || rollback "${services[@]}"
healthy "${services[@]}" || rollback "${services[@]}"
step "$component: $sha is up and healthy"

if [ "$component" = infra ] && [ "$convert" = true ]; then
  # Only sessions opened from now on use the new IDE images; open ones keep theirs.
  ide_line=$("$here/ide-images.sh" "$sha" "${ides[@]}" | tail -n 1)
  [[ "$ide_line" == IDE_IMAGES=* ]] || die "ide-images.sh did not finish"
  # The IDEs not converted keep their entry (and their older image).
  current=$(sed -n 's/^IDE_IMAGES=//p' "$env_file" | tail -n 1)
  merged=$(python3 -c 'import json, sys; old = json.loads(sys.argv[1] or "{}"); old.update(json.loads(sys.argv[2])); print(json.dumps(old, sort_keys=True))'     "$current" "${ide_line#IDE_IMAGES=}") || die "IDE_IMAGES in $env_file is not JSON"
  set_value IDE_IMAGES "$merged"
  dc up -d scripts-api scripts-worker
  healthy scripts-api scripts-worker || die "the API did not come back after the IDE images"
  step "infra: IDE images converted (${ides[*]:-all})"
elif [ "$component" = infra ]; then
  step "infra: no IDE image changed; none converted"
fi

# Images no container uses any more (older versions): the system disk is small.
docker image prune -af >/dev/null
step "done"
