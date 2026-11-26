#!/usr/bin/env bash
# The collector's unit tests, run with the image's own Python and module.
#
#   images/egress-log/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
docker run --rm -v "$here/test_egress_log.py:/opt/egress-log/test_egress_log.py:ro" \
  -w /opt/egress-log --entrypoint python3 "$image" -m unittest -v test_egress_log
echo "egress-log smoke ok"
