#!/bin/sh
# The Cloudflare token reaches Caddy only as its environment, read from the Docker secret here so
# it never sits in deploy/.env. Empty (no secret): Caddy issues an internal certificate instead,
# for local runs and the smoke test.
set -eu
if [ -s /run/secrets/cloudflare_dns_token ]; then
  CLOUDFLARE_API_TOKEN=$(cat /run/secrets/cloudflare_dns_token)
  export CLOUDFLARE_API_TOKEN
fi
exec "$@"
