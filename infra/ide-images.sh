#!/usr/bin/env bash
# The IDE images sessions run: /srv/exec/images/ide-<name>.sif, from the images CI published.
# Runs inside the VM, as root:
#
#   sudo infra/ide-images.sh <sha> [jupyter rstudio vscode terminal]
#
# Nothing is compiled here: each image is pulled by its CI tag (the SHA that passed the queue test)
# and only converted to .sif with the Apptainer of the Slurm image, as the queue test does. Each
# .sif is written beside the old one and renamed at the end, so an open session never sees half a
# file; sessions already running keep the version they started with.
set -euo pipefail

EXEC_ROOT=${EXEC_ROOT:-/srv/exec}
DEPLOY_DIR=${DEPLOY_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../deploy" && pwd)}
REGISTRY=${REGISTRY:-ghcr.io/didiprojects}

die() { echo "ide-images: $*" >&2; exit 1; }
step() { echo "ide-images: $*"; }

[ "$(id -u)" -eq 0 ] || die "run as root"
sha=${1:-}
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "usage: ide-images.sh <40-character commit sha> [ide...]"
shift
ides=("$@")
[ ${#ides[@]} -gt 0 ] || ides=(jupyter rstudio vscode terminal)

# The converter: the Slurm image deploy/.env pins (it carries Apptainer).
slurm_image=$(sed -n 's/^SLURM_IMAGE=//p' "$DEPLOY_DIR/.env" | tail -n 1)
[ -n "$slurm_image" ] || die "no SLURM_IMAGE in $DEPLOY_DIR/.env"
mountpoint -q "$EXEC_ROOT" || [ -n "${IDE_IMAGES_NO_MOUNT_CHECK:-}" ] || die "$EXEC_ROOT is not mounted: run infra/unlock.sh"

# Work space on the data disk: an image's tar and Apptainer's own temporary files are each about
# the image's size, more than the system disk should carry.
work="$EXEC_ROOT/images/.work"
install -d -m 0700 "$work"
trap 'rm -rf "$work"' EXIT

pull() { # the VM's network drops some connections (first install, 2026-12-02): retry a few times
  for attempt in 1 2 3 4 5; do
    docker pull -q "$1" >/dev/null && return 0
    step "pull of $1 failed (attempt $attempt), retrying"
    sleep 5
  done
  return 1
}

pull "$slurm_image" || die "cannot pull $slurm_image"
for ide in "${ides[@]}"; do
  case "$ide" in jupyter | rstudio | vscode | terminal) ;; *) die "unknown IDE '$ide'" ;; esac
  image="$REGISTRY/serverscripts-ide-$ide:$sha"
  step "$ide: pulling $image"
  pull "$image" || die "cannot pull $image"
  step "$ide: converting to .sif"
  docker save -o "$work/ide.tar" "$image"
  docker run --rm --entrypoint apptainer -v "$EXEC_ROOT/images:/images" \
    -e APPTAINER_TMPDIR=/images/.work -e APPTAINER_CACHEDIR=/images/.work/cache \
    "$slurm_image" build --force "/images/.work/ide-$ide.sif" docker-archive:///images/.work/ide.tar >/dev/null
  rm -f "$work/ide.tar"
  chmod 0644 "$work/ide-$ide.sif"
  mv -f "$work/ide-$ide.sif" "$EXEC_ROOT/images/ide-$ide.sif"
  docker rmi -f "$image" >/dev/null
  step "$ide: $EXEC_ROOT/images/ide-$ide.sif ($(du -h "$EXEC_ROOT/images/ide-$ide.sif" | cut -f1))"
done

step "done. For the admin's view, deploy/.env can say:"
printf 'IDE_IMAGES={'
sep=""
for ide in "${ides[@]}"; do
  printf '%s"%s": "%s"' "$sep" "$ide" "$REGISTRY/serverscripts-ide-$ide:$sha"
  sep=", "
done
printf '}\n'
