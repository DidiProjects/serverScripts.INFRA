#!/usr/bin/env bash
# Prepares the exec VM. Runs inside the VM, as root, from a copy of this repository:
#
#   sudo infra/bootstrap.sh
#
# Safe to rerun: each step checks before acting. The only interactive step is the first
# formatting of the data disk, which asks for the LUKS passphrase twice.
set -euo pipefail

DATA_DEVICE=${DATA_DEVICE:-/dev/disk/by-id/virtio-exec-data}
MAPPER_NAME=exec-data
EXEC_ROOT=${EXEC_ROOT:-/srv/exec}
SWAP_SIZE_GB=${SWAP_SIZE_GB:-8}

die() { echo "bootstrap: $*" >&2; exit 1; }
step() { echo "bootstrap: $*"; }

[ "$(id -u)" -eq 0 ] || die "run as root"
# shellcheck source=/dev/null
. /etc/os-release
[ "$ID" = ubuntu ] || die "expected Ubuntu, found $ID"

export DEBIAN_FRONTEND=noninteractive

apt_repo() { # name, key url, repo line
  # apt reads a keyring by its extension: .asc is armored text, .gpg is binary. Tailscale serves
  # a binary key (*.noarmor.gpg) and Docker an armored one, so the extension follows the URL.
  local ext=asc
  case "$2" in *.gpg) ext=gpg ;; esac
  local key=/etc/apt/keyrings/$1.$ext list=/etc/apt/sources.list.d/$1.list
  local line="deb [signed-by=$key] $3"
  # Compared by content, so a rerun repairs a repository left half-configured.
  if [ ! -s "$key" ] || [ "$(cat "$list" 2>/dev/null)" != "$line" ]; then
    install -d -m 0755 /etc/apt/keyrings
    curl -fsSL "$2" -o "$key"
    chmod a+r "$key"
    echo "$line" >"$list"
    apt-get update -q
  fi
}

# --- Swap: keeps a memory spike inside the VM from reaching the host's OOM killer ----------------
if ! swapon --show=NAME --noheadings | grep -qx /swapfile; then
  step "swap ${SWAP_SIZE_GB} GB"
  [ -f /swapfile ] || { fallocate -l "${SWAP_SIZE_GB}G" /swapfile; chmod 600 /swapfile; mkswap /swapfile >/dev/null; }
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
fi

# --- Docker -----------------------------------------------------------------------------------------
apt_repo docker https://download.docker.com/linux/ubuntu/gpg \
  "https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable"
if ! command -v docker >/dev/null; then
  step "docker"
  apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-compose-plugin
fi
# Docker must not start before the data disk is unlocked: its bind mounts would otherwise create
# empty directories on the system disk and the services would start without their data.
# unlock.sh starts it once /srv/exec is mounted.
install -d /etc/systemd/system/docker.service.d
cat >/etc/systemd/system/docker.service.d/10-exec.conf <<EOF
[Unit]
ConditionPathIsMountPoint=$EXEC_ROOT
EOF
systemctl daemon-reload
systemctl disable --quiet docker.service docker.socket

# --- Tailscale: admin access; joining the tailnet (tailscale up) is done by hand --------------------
apt_repo tailscale "https://pkgs.tailscale.com/stable/ubuntu/$VERSION_CODENAME.noarmor.gpg" \
  "https://pkgs.tailscale.com/stable/ubuntu $VERSION_CODENAME main"
command -v tailscale >/dev/null || { step "tailscale"; apt-get install -y -q tailscale; }

# --- Data disk: LUKS2 + XFS with project quotas -----------------------------------------------------
[ -b "$DATA_DEVICE" ] || die "data disk $DATA_DEVICE not found"
if ! cryptsetup isLuks "$DATA_DEVICE"; then
  # Anything already on the disk (a filesystem, a partition table) may be data: refuse.
  [ -z "$(blkid -p -o value -s TYPE "$DATA_DEVICE" 2>/dev/null)" ] \
    || die "$DATA_DEVICE has a signature and is not LUKS; refusing to format it"
  step "formatting $DATA_DEVICE with LUKS2 (asks for the passphrase twice)"
  cryptsetup luksFormat --type luks2 --pbkdf argon2id "$DATA_DEVICE"
  step "opening $DATA_DEVICE (asks for the passphrase)"
  cryptsetup open "$DATA_DEVICE" "$MAPPER_NAME"
  mkfs.xfs -q -L exec-data "/dev/mapper/$MAPPER_NAME"
fi

# The mount point is immutable while empty: if something writes to /srv/exec with the data disk
# locked, it fails instead of filling the system disk.
if ! mountpoint -q "$EXEC_ROOT"; then
  mkdir -p "$EXEC_ROOT"
  chattr +i "$EXEC_ROOT"
fi
if ! grep -q " $EXEC_ROOT xfs " /etc/fstab; then
  echo "/dev/mapper/$MAPPER_NAME $EXEC_ROOT xfs noauto,nofail,prjquota,noatime 0 0" >>/etc/fstab
  systemctl daemon-reload
fi

if [ -e "/dev/mapper/$MAPPER_NAME" ] && ! mountpoint -q "$EXEC_ROOT"; then
  mount "$EXEC_ROOT"
fi
# Readers of the secrets that do not run as root (deploy/compose.yml, secrets; infra/unlock.sh
# gives every secret file this group).
getent group exec-secrets >/dev/null || groupadd --system --gid 9990 exec-secrets

if mountpoint -q "$EXEC_ROOT"; then
  step "layout of $EXEC_ROOT"
  for dir in projects mnt prep-logs activity llm slurm-logs images models llm db/mariadb \
             git-mirrors pkg-cache; do
    install -d -m 0755 "$EXEC_ROOT/$dir"
  done
  # The scripts-db runs as postgres (70) from the start (deploy/compose.yml).
  install -d -o 70 -g 70 -m 0700 "$EXEC_ROOT/db/postgres"
  install -d -m 0700 "$EXEC_ROOT/secrets"
  # OpenBao's image runs as openbao (100:1000) and tries to chown its data folder, which it cannot,
  # whenever the folder is someone else's (first start on the VM, 2026-12-02: "chown:
  # /openbao/file: Operation not permitted" in a restart loop).
  install -d -o 100 -g 1000 -m 0700 "$EXEC_ROOT/openbao"
  # Written by infra/openbao-setup.sh, which needs the stack up; until then an empty file, or
  # Compose refuses to create the scripts-api ("bind source path does not exist").
  [ -e "$EXEC_ROOT/secrets/openbao_secret_id" ] \
    || install -m 0440 -o root -g 9990 /dev/null "$EXEC_ROOT/secrets/openbao_secret_id"
  # The edge's certificates and state, owned by its image's user (images/caddy).
  install -d -o 996 -g 996 -m 0700 "$EXEC_ROOT/caddy" "$EXEC_ROOT/caddy/data" "$EXEC_ROOT/caddy/config"
else
  step "data disk locked: run infra/unlock.sh, then this script again to create the layout"
fi

step "done"
