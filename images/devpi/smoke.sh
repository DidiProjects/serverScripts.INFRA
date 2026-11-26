#!/usr/bin/env bash
# devpi-server starts, serves the root/pypi mirror index and refuses an upload.
#
#   images/devpi/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}
name=devpi-smoke-$$
docker run -d --name "$name" "$image" >/dev/null
trap 'docker rm -f "$name" >/dev/null' EXIT
# The first start runs a temporary server on 127.0.0.1 to configure root/pypi: wait for the real one.
for _ in $(seq 1 120); do
  docker logs "$name" 2>&1 | grep -q "Serving on http://0.0.0.0:3141" && break
  sleep 1
done
docker exec -i "$name" python - <<'PY'
import json, urllib.error, urllib.request
req = urllib.request.Request("http://127.0.0.1:3141/root/pypi", headers={"Accept": "application/json"})
info = urllib.request.urlopen(req).read()
index = json.loads(info)["result"]
assert index["type"] == "mirror" and index.get("mirror_no_project_list") is True, index
try:
    urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:3141/root/pypi/", data=b"x", method="POST"))
    raise SystemExit("devpi accepted an upload to root/pypi")
except urllib.error.HTTPError as e:
    assert e.code >= 400, e.code
print("devpi smoke ok")
PY
