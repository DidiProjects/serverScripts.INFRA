#!/usr/bin/env bash
# code-server refuses an unknown flag at start, which would only show once a person opened a
# session: every flag the proxy config passes must be one this code-server knows.
#
#   images/ide-vscode/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}

docker run --rm --entrypoint bash "$image" -euo pipefail -c '
help=$(code-server --help)
flags=$(grep -oE "\"--[a-z-]+" /usr/local/etc/jupyter/jupyter_server_config.py | tr -d "\"")
for flag in $flags; do
  grep -q -- "$flag" <<<"$help" || { echo "code-server does not know $flag"; exit 1; }
done
for u in rstudio ubuntu; do ! id "$u" >/dev/null 2>&1 || { echo "user $u is in the image"; exit 1; }; done
[ -f /usr/lib/code-server/lib/vscode/extensions/exec-session-notice/package.json ] \
  || { echo "session notice extension missing"; exit 1; }
grep -q __exec_notice /etc/bash.bashrc
code-server --version
jupyterhub-singleuser --version
R --version | head -1
'
