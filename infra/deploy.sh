#!/usr/bin/env bash
# Puts a version into service. Runs inside the VM, as root; infra/deploy-vm.sh calls it from the
# physical server (docs/OPERACAO.md, section 3):
#
#   sudo infra/deploy.sh api <sha>                 the scripts-api and its worker (migrations first)
#   sudo infra/deploy.sh infra <sha> [ide... | -]  this repository's images (the manual Images
#                                                  workflow), then the IDE images named (all when
#                                                  none, none with -)
#   sudo infra/deploy.sh config <sha> <backup.tar> deploy/ as of <sha> (a merge to main), with the
#                                                  images already in service
#
# api and infra change only image tags in deploy/.env; if the services do not come up healthy, the
# previous tags go back and the script fails (migrations are compatible with the previous version,
# so the old API runs on the new schema). config changes no tag: it recreates what compose.yml
# changed and restarts the services that mount a changed file; if they do not come up healthy, the
# files in <backup.tar> (deploy-vm.sh took them before copying) go back. Nothing is built here.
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
usage() { die "usage: deploy.sh api <sha> | infra <sha> [ide... | -] | config <sha> <backup.tar>  (sha: 40 characters)"; }
case "$component" in api | infra | config) ;; *) usage ;; esac
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || usage
if [ "$component" = config ]; then
  previous_files=${3:-}
  [ -f "$previous_files" ] && [ $# -eq 3 ] || usage
  set -- "$1" "$2"
fi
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

if [ "$component" = config ]; then
  root=$(dirname "$DEPLOY_DIR")
  before=$(mktemp -d)
  trap 'rm -rf "$before" "$backup" "$previous_files"' EXIT
  tar -xf "$previous_files" -C "$before"
  # A mounted file that changed reaches its container only on a restart: compose recreates a
  # service when its definition changes, not when a file it mounts does.
  changed=()
  while IFS= read -r -d '' file; do
    cmp -s "$root/$file" "$before/$file" || changed+=("$root/$file")
  done < <(cd "$root" && find deploy/config -type f -print0)
  while IFS= read -r -d '' file; do
    [ -e "$root/$file" ] || changed+=("$root/$file")
  done < <(cd "$before" && find deploy/config -type f -print0 2>/dev/null)
  restart=()
  if [ ${#changed[@]} -gt 0 ]; then
    mapfile -t restart < <(dc config --format json | python3 -c '
import json, sys
changed = sys.argv[1:]
for name, service in json.load(sys.stdin)["services"].items():
    for volume in service.get("volumes", []):
        source = volume.get("source", "")
        if volume.get("type") == "bind" and any(f == source or f.startswith(source.rstrip("/") + "/") for f in changed):
            print(name)
            break
' "${changed[@]}")
  fi
  config_back() {
    step "putting the previous deploy/ files back"
    tar -xf "$previous_files" -C "$root"
    dc up -d || true
    [ ${#restart[@]} -eq 0 ] || dc restart "${restart[@]}" || true
    die "config $sha did not come up healthy; the previous files are back"
  }
  step "config: files changed: ${#changed[@]}; services to restart: ${restart[*]:-none}"
  dc up -d || config_back
  [ ${#restart[@]} -eq 0 ] || dc restart "${restart[@]}" || config_back
  healthy || config_back
  step "config: $sha is up and healthy"
  exit 0
fi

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
