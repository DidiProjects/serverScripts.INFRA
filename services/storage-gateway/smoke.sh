#!/usr/bin/env bash
# The gateway's tests inside its image, as root with real people and groups (useradd), so setpriv
# and the kernel's permissions are exercised for real.
#
#   services/storage-gateway/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
docker run --rm -v "$here/test_gateway.py:/opt/storage-gateway/test_gateway.py:ro" \
  -w /opt/storage-gateway --entrypoint python3 "$image" -m unittest -v test_gateway
echo "storage-gateway smoke ok"
