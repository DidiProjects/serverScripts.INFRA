#!/usr/bin/env bash
# apt-get for every image: update, upgrade and install as one unit, up to five tries. Mounted from
# the bake named context "shared".
#
#   apt.sh <package or .deb>...
#
# Ubuntu's mirrors fail mid-sync now and then (CI, 2026-11-26: "Mirror sync in progress", and an
# index ahead of the pool answering 404 for the new .deb), so the whole unit is retried, not only
# the update. upgrade: base images pinned by digest age (Trivy found 89 fixed critical CVEs in
# rocker/rstudio's linux-libc-dev).
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
# A mirror that stops answering must fail the try, not hang the build (a local build sat for
# 30 minutes on one).
cat >/etc/apt/apt.conf.d/80-exec-timeouts <<'EOF'
Acquire::http::Timeout "30";
Acquire::https::Timeout "30";
Acquire::Retries "3";
EOF

for attempt in 1 2 3 4 5; do
  if apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends "$@"; then
    rm -rf /var/lib/apt/lists/*
    exit 0
  fi
  echo "apt: attempt $attempt failed, retrying in 30 s" >&2
  sleep 30
done
exit 1
