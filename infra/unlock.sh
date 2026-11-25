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

systemctl start docker
step "docker started"

# The profiles to run come from COMPOSE_PROFILES in deploy/.env.
if [ -f "$DEPLOY_DIR/compose.yml" ] && [ -f "$DEPLOY_DIR/.env" ]; then
  docker compose --project-directory "$DEPLOY_DIR" up -d
  step "services up"
else
  step "no deploy/compose.yml or deploy/.env yet: nothing to start"
fi
