#!/usr/bin/env bash
# The session notice extension is installed and enabled in JupyterLab.
#
#   images/ide-jupyter/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}

docker run --rm --entrypoint bash "$image" -euo pipefail -c '
list=$(jupyter labextension list 2>&1)
grep -E "exec-session-notice.*enabled.*OK" <<<"$list" || { echo "$list"; exit 1; }
grep -q __exec_notice /etc/bash.bashrc
'
