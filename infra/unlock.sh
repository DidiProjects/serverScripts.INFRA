#!/usr/bin/env bash
# After a reboot: unlocks the data disk, mounts /srv/exec and brings the platform up.
# Runs inside the VM, as root, over SSH (Tailscale):
#
#   sudo infra/unlock.sh
#
# The LUKS passphrase is typed here and never stored on the server (plan, decision 12.19).
set -euo pipefail

DATA_DEVICE=${DATA_DEVICE:-/dev/disk/by-id/virtio-exec-data}
MAPPER_NAME=exec-data
EXEC_ROOT=${EXEC_ROOT:-/srv/exec}
DEPLOY_DIR=${DEPLOY_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../deploy" && pwd)}

die() { echo "unlock: $*" >&2; exit 1; }
step() { echo "unlock: $*"; }

[ "$(id -u)" -eq 0 ] || die "run as root"
[ -b "$DATA_DEVICE" ] || die "data disk $DATA_DEVICE not found"

if [ ! -e "/dev/mapper/$MAPPER_NAME" ]; then
  step "opening the data disk (asks for the passphrase)"
  cryptsetup open "$DATA_DEVICE" "$MAPPER_NAME"
fi
if ! mountpoint -q "$EXEC_ROOT"; then
  mount "$EXEC_ROOT"
fi
step "$EXEC_ROOT mounted"

# Every secret root:exec-secrets 0440 (deploy/compose.yml, secrets), whatever it was written with:
# the services that do not run as root read theirs through the group.
if [ -d "$EXEC_ROOT/secrets" ]; then
  find "$EXEC_ROOT/secrets" -maxdepth 1 -type f -exec chown root:9990 {} + -exec chmod 0440 {} +
fi

systemctl start docker
step "docker started"

# The profiles to run come from COMPOSE_PROFILES in deploy/.env.
if [ -f "$DEPLOY_DIR/compose.yml" ] && [ -f "$DEPLOY_DIR/.env" ]; then
  docker compose --project-directory "$DEPLOY_DIR" up -d
  step "services up"
  # OpenBao starts sealed after every reboot: without it no project's files open (500 on every
  # listing). The key is typed here, as the LUKS passphrase, and reaches bao through stdin, never a
  # command line.
  dc() { docker compose --project-directory "$DEPLOY_DIR" "$@"; }
  # bao status exits 0 unsealed, 2 sealed, 1 unreachable. Under set -e the sealed case killed this
  # script silently right after "services up", so no reboot ever unsealed it (2026-12-04).
  bao_state() {
    local code=0
    dc exec -T openbao bao status -address=http://127.0.0.1:8200 >/dev/null 2>&1 || code=$?
    case "$code" in 0) echo unsealed ;; 2) echo sealed ;; *) echo down ;; esac
  }
  if grep -qx openbao <<<"$(dc ps --services --status running)"; then
    state=down
    for _ in $(seq 1 60); do
      state=$(bao_state)
      [ "$state" != down ] && break
      sleep 1
    done
    [ "$state" != down ] || die "OpenBao did not answer in 60 s: see 'docker compose logs openbao', then run this again"
    for attempt in 1 2 3; do
      [ "$state" = sealed ] || break
      read -rsp "unlock: OpenBao unseal key: " unseal_key
      echo
      # bao reads the key only from a terminal or its arguments: a shell inside the openbao
      # container reads it from stdin and hands it over there, where no job or session can see it.
      printf '%s
' "$unseal_key" | dc exec -T openbao         sh -c 'read -r key; exec bao operator unseal -address=http://127.0.0.1:8200 "$key"' >/dev/null 2>&1 ||
        step "the key was refused (attempt $attempt of 3)"
      unset unseal_key
      state=$(bao_state)
    done
    [ "$state" = unsealed ] || die "OpenBao is still sealed: project files stay closed until this runs again with the unseal key"
    step "OpenBao unsealed"
  else
    die "the openbao service is not running: see 'docker compose ps'"
  fi

  # Whatever failed while OpenBao was sealed comes back now; the platform is up only when every
  # long-running service is.
  for _ in $(seq 1 60); do
    bad=$(dc ps -a --format '{{.Service}} {{.State}} {{if .Health}}{{.Health}}{{else}}-{{end}} {{.ExitCode}}' |
      awk '$1 == "scripts-migrate" || $1 == "slurm-setup" { if (!($2 == "exited" && $4 == 0) && $2 != "running") print $1; next }
           $2 != "running" || $3 == "unhealthy" || $3 == "starting" { print $1 }')
    [ -z "$bad" ] && break
    sleep 5
  done
  [ -z "$bad" ] || die "not healthy after 5 min: $(echo "$bad" | tr '
' ' ')(docker compose ps; docker compose logs <service>)"
  step "platform up: every service running and healthy"
else
  step "no deploy/compose.yml or deploy/.env yet: nothing to start"
fi
