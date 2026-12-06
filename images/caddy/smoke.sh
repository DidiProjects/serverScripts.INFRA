#!/usr/bin/env bash
# The edge with deploy/config/edge/Caddyfile (Caddy's own CA instead of DNS-01): /healthz answers,
# /internal/* never leaves the VM, the security headers are there and no log carries a project file
# name (session paths, query strings). The local entry (plan 5.10) serves the service sessions'
# routes and nothing else.
#
#   images/caddy/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}
here=$(cd "$(dirname "$0")/../.." && pwd)
net=edge-smoke-$$
name=edge-smoke-$$
docker network create "$net" >/dev/null
trap 'docker rm -f "$name" >/dev/null 2>&1; docker network rm "$net" >/dev/null' EXIT
docker run -d --name "$name" --network "$net" -e PUBLIC_HOST=scripts.example.com -e LOCAL_HOST=scripts-local.example.com -e EDGE_TLS=internal_ca \
  -v "$here/deploy/config/edge:/etc/caddy:ro" "$image" >/dev/null
[ "$(docker exec "$name" id -u)" != 0 ] || { echo "edge runs as root"; exit 1; }

get() {
  local ip
  ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name")
  docker run --rm --network "$net" curlimages/curl:8.17.0 -sk --max-time 5 \
    --resolve "scripts.example.com:8443:$ip" --resolve "scripts-local.example.com:8444:$ip" "$@"
}
for _ in $(seq 1 30); do
  [ "$(get -o /dev/null -w '%{http_code}' https://scripts.example.com:8443/healthz)" = 200 ] && break
  sleep 1
done
[ "$(get -o /dev/null -w '%{http_code}' https://scripts.example.com:8443/healthz)" = 200 ]
[ "$(get -o /dev/null -w '%{http_code}' https://scripts.example.com:8443/internal/slurm/events)" = 404 ]
get -I https://scripts.example.com:8443/healthz | grep -qi '^strict-transport-security: max-age=31536000'
get -I https://scripts.example.com:8443/healthz | grep -qi '^server:' && { echo "edge names its server"; exit 1; }
get -o /dev/null https://scripts.example.com:8443/user/ana/lab/tree/private.R || true
get -o /dev/null 'https://scripts.example.com:8443/v1/projects/p/files?path=secret.csv' || true
docker logs "$name" 2>&1 | grep -qE 'private\.R|secret\.csv' && { echo "edge logged a project file name"; exit 1; }
# The local entry: /v1/services reaches for the API (502 here, there is none), the rest is 404.
local_code() { get -o /dev/null -w '%{http_code}' "https://scripts-local.example.com:8444$1"; }
[ "$(local_code /v1/services)" = 502 ] || { echo "local entry: /v1/services not relayed"; exit 1; }
[ "$(local_code /v1/services/abc/http/v1/models)" = 502 ] || { echo "local entry: a service's path not relayed"; exit 1; }
for path in /v1/me /v1/servicesx /hub/login /user/ana/lab /healthz /internal/slurm/events /; do
  [ "$(local_code "$path")" = 404 ] || { echo "local entry serves $path"; exit 1; }
done
echo "edge smoke ok"
