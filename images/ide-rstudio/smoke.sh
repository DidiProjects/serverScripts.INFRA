#!/usr/bin/env bash
# The pieces jupyter-rsession-proxy relies on: rserver able to listen on a socket, the proxy
# registered with the single-user server, and no image user besides the person.
#
#   images/ide-rstudio/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}

docker run --rm --entrypoint bash "$image" -euo pipefail -c '
help=$(/usr/lib/rstudio-server/bin/rserver --help)
for flag in --www-socket --server-data-dir --database-config-file --www-root-path; do
  grep -q -- "$flag" <<<"$help" || { echo "rserver does not know $flag"; exit 1; }
done
/opt/ide/bin/python -c "
from importlib.metadata import entry_points
names = [e.name for e in entry_points(group=\"jupyter_serverproxy_servers\")]
assert names == [\"rstudio\"], names
"
grep -qx "session-timeout-minutes=0" /etc/rstudio/rsession.conf
for u in rstudio ubuntu; do ! id "$u" >/dev/null 2>&1 || { echo "user $u is in the image"; exit 1; }; done
jupyterhub-singleuser --version
R --version | head -1
'
