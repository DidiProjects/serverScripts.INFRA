#!/usr/bin/env bash
# ttyd refuses an unknown flag at start, which would only show once a person opened a session:
# every flag the proxy config passes must be one this ttyd knows.
#
#   images/ide-terminal/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}

docker run --rm --entrypoint bash "$image" -euo pipefail -c '
help=$(ttyd --help 2>&1)
flags=$(grep -oE "\"--[a-z-]+" /usr/local/etc/jupyter/jupyter_server_config.py | tr -d "\"")
for flag in $flags; do
  grep -q -- "$flag" <<<"$help" || { echo "ttyd does not know $flag"; exit 1; }
done
for u in rstudio ubuntu; do ! id "$u" >/dev/null 2>&1 || { echo "user $u is in the image"; exit 1; }; done
grep -q __exec_notice /etc/bash.bashrc
tmux -f /etc/tmux.conf -L smoke new-session -d -s main "sleep 1"
ttyd --version
tmux -V
jupyterhub-singleuser --version
R --version | head -1
'
