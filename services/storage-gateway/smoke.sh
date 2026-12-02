#!/usr/bin/env bash
# The gateway's tests inside its image, as root with real people and groups (useradd), so setpriv
# and the kernel's permissions are exercised for real, on a real XFS with project quotas (4.4).
#
#   services/storage-gateway/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
xfs=/var/lib/gw-smoke-$$
helper=gw-smoke-xfs-$$

# The XFS lives in a loop file mounted by a privileged helper and shared into the test container,
# so the gateway itself runs with exactly Compose's capabilities and Docker's default seccomp.
# bookworm's xfsprogs: newer ones format features older kernels (WSL2 5.15) cannot mount.
# The mount was propagated to the host: removing the helper alone would leave it (and its loop
# device) behind, so it unmounts first.
cleanup() {
  docker exec "$helper" sh -c 'umount /x/fs && rmdir /x/fs' >/dev/null 2>&1 || true
  docker rm -f "$helper" >/dev/null 2>&1 || true
  MSYS_NO_PATHCONV=1 docker run --rm -v "$(dirname "$xfs"):/parent" --entrypoint rmdir "$image" \
    "/parent/$(basename "$xfs")" >/dev/null 2>&1 || true
}
trap cleanup EXIT
MSYS_NO_PATHCONV=1 docker run -d --name "$helper" --privileged -v "$xfs:/x:rshared" \
  debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e sh -c '
    set -e
    apt-get -qq update >/dev/null && apt-get -qq install -y --no-install-recommends xfsprogs >/dev/null
    truncate -s 400M /img && mkfs.xfs -q /img && mkdir -p /x/fs && mount -o loop,prjquota /img /x/fs
    echo MOUNTED
    sleep 1800' >/dev/null
for _ in $(seq 1 60); do
  docker logs "$helper" 2>&1 | grep -q MOUNTED && break
  docker inspect -f '{{.State.Running}}' "$helper" | grep -q true || { docker logs "$helper"; exit 1; }
  sleep 2
done
docker logs "$helper" 2>&1 | grep -q MOUNTED || { echo "XFS helper did not mount"; exit 1; }

# FUSE for gocryptfs and the capabilities of deploy/compose.yml.
MSYS_NO_PATHCONV=1 docker run --rm --device /dev/fuse --security-opt apparmor=unconfined \
  --cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --cap-add CHOWN --cap-add SYS_ADMIN \
  -v "$xfs:/xfs:rslave" -e GW_TEST_ROOT=/xfs/fs \
  -v "$here/test_gateway.py:/opt/storage-gateway/test_gateway.py:ro" \
  -w /opt/storage-gateway --entrypoint python3 "$image" -m unittest -v test_gateway
echo "storage-gateway smoke ok"
