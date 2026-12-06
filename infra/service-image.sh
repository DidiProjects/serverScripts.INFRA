#!/usr/bin/env bash
# A service session's image (plan 5.10, roadmap 9.1): /srv/exec/images/services/<digest>.sif, from
# an image a client's CI published. Runs inside the VM, as root, when the admin registers the
# image for a client:
#
#   sudo infra/service-image.sh ghcr.io/didiprojects/<name>@sha256:<digest>
#
# As with the IDEs, nothing is compiled here: the image is pulled by its digest and only converted
# to .sif with the Apptainer of the Slurm image. Named by the digest, a .sif never changes: a new
# version is a new file, and the sessions running keep theirs.
set -euo pipefail

EXEC_ROOT=${EXEC_ROOT:-/srv/exec}
DEPLOY_DIR=${DEPLOY_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../deploy" && pwd)}

die() { echo "service-image: $*" >&2; exit 1; }
step() { echo "service-image: $*"; }

[ "$(id -u)" -eq 0 ] || die "run as root"
ref=${1:-}
# Only the platform's own registry, and only by digest: a tag can be moved after the admin looked.
[[ "$ref" =~ ^ghcr\.io/didiprojects/[a-z0-9][a-z0-9._-]*@sha256:([0-9a-f]{64})$ ]] \
  || die "usage: service-image.sh ghcr.io/didiprojects/<name>@sha256:<64 hex>"
digest=${BASH_REMATCH[1]}
target="$EXEC_ROOT/images/services/$digest.sif"
[ ! -f "$target" ] || { step "$target already there"; exit 0; }

slurm_image=$(sed -n 's/^SLURM_IMAGE=//p' "$DEPLOY_DIR/.env" | tail -n 1)
[ -n "$slurm_image" ] || die "no SLURM_IMAGE in $DEPLOY_DIR/.env"
mountpoint -q "$EXEC_ROOT" || [ -n "${IDE_IMAGES_NO_MOUNT_CHECK:-}" ] || die "$EXEC_ROOT is not mounted: run infra/unlock.sh"

install -d -m 0755 "$EXEC_ROOT/images/services"
work="$EXEC_ROOT/images/.work-service"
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
step "pulling $ref"
pull "$ref" || die "cannot pull $ref"
step "converting to .sif"
docker save -o "$work/service.tar" "$ref"
docker run --rm --entrypoint apptainer -v "$EXEC_ROOT/images:/images" \
  -e APPTAINER_TMPDIR=/images/.work-service -e APPTAINER_CACHEDIR=/images/.work-service/cache \
  "$slurm_image" build --force "/images/.work-service/service.sif" docker-archive:///images/.work-service/service.tar >/dev/null
chmod 0644 "$work/service.sif"
mv -f "$work/service.sif" "$target"
docker rmi -f "$ref" >/dev/null
step "$target ($(du -h "$target" | cut -f1))"
