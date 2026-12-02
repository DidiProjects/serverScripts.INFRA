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
  # OpenBao starts sealed: without it no project opens. The key is typed here, as the LUKS
  # passphrase, and reaches bao through stdin, never a command line.
  if docker compose --project-directory "$DEPLOY_DIR" ps --services --status running | grep -qx openbao; then
    for _ in $(seq 1 30); do
      docker compose --project-directory "$DEPLOY_DIR" exec -T openbao \
        bao status -address=http://127.0.0.1:8200 >/dev/null 2>&1
      [ $? -ne 1 ] && break
      sleep 1
    done
    if docker compose --project-directory "$DEPLOY_DIR" exec -T openbao \
      bao status -address=http://127.0.0.1:8200 -format=json 2>/dev/null | grep -q '"sealed": true'; then
      read -rsp "unlock: OpenBao unseal key: " unseal_key
      echo
      # bao reads the key only from a terminal or its arguments: a shell inside the openbao
      # container reads it from stdin and hands it over there, where no job or session can see it.
      printf '%s\n' "$unseal_key" | docker compose --project-directory "$DEPLOY_DIR" exec -T openbao \
        sh -c 'read -r key; exec bao operator unseal -address=http://127.0.0.1:8200 "$key"' >/dev/null
      unset unseal_key
      step "OpenBao unsealed"
    fi
  fi
else
  step "no deploy/compose.yml or deploy/.env yet: nothing to start"
fi
