#!/usr/bin/env bash
# Creates the "exec" VM on a KVM/libvirt host. Runs on the host, as root.
#
#   sudo SSH_PUBKEY_FILE=~/.ssh/id_ed25519.pub infra/create-vm.sh
#
# Sizes and paths come from the environment (defaults below, plan decision 12.19). Running it
# again with the VM already defined does nothing: the disks are never recreated.
set -euo pipefail

VM_NAME=${VM_NAME:-server-scripts}
VM_VCPUS=${VM_VCPUS:-24}
VM_MEMORY_MB=${VM_MEMORY_MB:-110592}
VM_ADMIN_USER=${VM_ADMIN_USER:-ops}
SYS_DISK_GB=${SYS_DISK_GB:-60}
SYS_DISK_PATH=${SYS_DISK_PATH:-/var/lib/libvirt/images/${VM_NAME}-sys.qcow2}
DATA_DISK_GB=${DATA_DISK_GB:-300}
DATA_DISK_PATH=${DATA_DISK_PATH:-/mnt/storage/${VM_NAME}-data.qcow2}
LIBVIRT_NETWORK=${LIBVIRT_NETWORK:-default}
IMAGE_DIR=${IMAGE_DIR:-/var/lib/libvirt/images}
IMAGE_BASE_URL=${IMAGE_BASE_URL:-https://cloud-images.ubuntu.com/noble/current}
IMAGE_FILE=noble-server-cloudimg-amd64.img
SSH_PUBKEY_FILE=${SSH_PUBKEY_FILE:?set SSH_PUBKEY_FILE to the public key allowed into the VM}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

die() { echo "create-vm: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root"
for cmd in virsh virt-install qemu-img curl sha256sum; do
  command -v "$cmd" >/dev/null || die "$cmd not found"
done
[ -r "$SSH_PUBKEY_FILE" ] || die "cannot read $SSH_PUBKEY_FILE"
grep -qE '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+) ' "$SSH_PUBKEY_FILE" || die "$SSH_PUBKEY_FILE is not an SSH public key"

if virsh dominfo "$VM_NAME" >/dev/null 2>&1; then
  echo "create-vm: VM $VM_NAME already exists, nothing to do"
  exit 0
fi
for disk in "$SYS_DISK_PATH" "$DATA_DISK_PATH"; do
  # A leftover disk may hold a previous installation's data: never overwrite it silently.
  [ ! -e "$disk" ] || die "$disk exists but VM $VM_NAME does not; remove it or point to another path"
done

# Base image, checked against Ubuntu's published checksums.
mkdir -p "$IMAGE_DIR"
base="$IMAGE_DIR/$IMAGE_FILE"
sums=$(curl -fsSL "$IMAGE_BASE_URL/SHA256SUMS")
expected=$(awk -v f="*$IMAGE_FILE" '$2 == f { print $1 }' <<<"$sums")
[ -n "$expected" ] || die "no checksum for $IMAGE_FILE"
if [ ! -f "$base" ] || ! echo "$expected  $base" | sha256sum -c --quiet - 2>/dev/null; then
  echo "create-vm: downloading $IMAGE_FILE"
  curl -fL --retry 3 -o "$base.part" "$IMAGE_BASE_URL/$IMAGE_FILE"
  echo "$expected  $base.part" | sha256sum -c --quiet - || die "checksum mismatch for $IMAGE_FILE"
  mv "$base.part" "$base"
fi

# System disk: a full copy (not a backing-file overlay), so updating the base image never
# touches a running VM. Data disk: thin qcow2, grows with use up to DATA_DISK_GB.
qemu-img convert -O qcow2 "$base" "$SYS_DISK_PATH"
qemu-img resize "$SYS_DISK_PATH" "${SYS_DISK_GB}G"
mkdir -p "$(dirname "$DATA_DISK_PATH")"
qemu-img create -f qcow2 "$DATA_DISK_PATH" "${DATA_DISK_GB}G"

# Older osinfo databases (Debian 12's) do not know Ubuntu 24.04; the generic profile gives the
# same virtio devices.
os_variant=linux2022
virt-install --osinfo list 2>/dev/null | grep -qE '(^|[ ,])ubuntu24\.04(,|$)' && os_variant=ubuntu24.04

user_data=$(mktemp)
trap 'rm -f "$user_data"' EXIT
pubkey=$(head -n1 "$SSH_PUBKEY_FILE")
sed -e "s|@ADMIN_USER@|$VM_ADMIN_USER|g" -e "s|@SSH_PUBKEY@|$pubkey|g" -e "s|@HOSTNAME@|$VM_NAME|g" \
  "$here/cloud-init.yaml" >"$user_data"

# Free page reporting: memory the VM frees (an ended session) goes back to the host within
# seconds, so an idle VM holds only what its services use. It does not make overcommit safe:
# VM_MEMORY_MB is what Slurm promises to sessions, and the host must really have it.
#
# The data disk carries a fixed serial so the VM finds it at /dev/disk/by-id/virtio-exec-data
# whatever order the kernel enumerates the disks in.
virt-install \
  --name "$VM_NAME" \
  --vcpus "$VM_VCPUS" \
  --memory "$VM_MEMORY_MB" \
  --cpu host-passthrough \
  --osinfo "$os_variant" \
  --import \
  --disk "path=$SYS_DISK_PATH,format=qcow2,bus=virtio" \
  --disk "path=$DATA_DISK_PATH,format=qcow2,bus=virtio,serial=exec-data" \
  --network "network=$LIBVIRT_NETWORK,model=virtio" \
  --cloud-init "user-data=$user_data" \
  --memballoon model=virtio \
  --xml ./devices/memballoon/@freePageReporting=on \
  --graphics none \
  --noautoconsole

virsh autostart "$VM_NAME"
echo "create-vm: VM $VM_NAME created; find its address with: virsh domifaddr $VM_NAME --source lease"
# virt-install runs the first boot with its install configuration, where a reboot powers the VM
# off (seen 2026-11-25); the stored configuration restarts it from then on.
echo "create-vm: the first reboot inside the VM powers it off: start it again with: virsh start $VM_NAME"
