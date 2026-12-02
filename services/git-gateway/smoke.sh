#!/usr/bin/env bash
# The gateway's tests, with the image's own git, Python and modules: a local upstream, clone,
# push, refusals, links, limits and the GitHub App token flow.
#
#   services/git-gateway/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
docker run --rm --user 993 -v "$here/test_gateway.py:/opt/git-gateway/test_gateway.py:ro" \
  -w /opt/git-gateway --entrypoint python3 "$image" -m unittest -v test_gateway
echo "git-gateway smoke ok"
