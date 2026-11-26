#!/usr/bin/env bash
# The pieces jupyter-rsession-proxy relies on: rserver able to listen on a socket, the proxy
# registered with the single-user server, rsession options it knows (an unknown one stops R from
# starting), and no image user besides the person.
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
# rserver normally hands rsession the path to libR.
rsession_help=$(LD_LIBRARY_PATH="$(R RHOME)/lib" /usr/lib/rstudio-server/bin/rsession --help)
for option in $(cut -d= -f1 /etc/rstudio/rsession.conf); do
  grep -q -- "--$option" <<<"$rsession_help" || { echo "rsession does not know $option"; exit 1; }
done
grep -qx "allow-file-downloads=0" /etc/rstudio/rsession.conf
for u in rstudio ubuntu; do ! id "$u" >/dev/null 2>&1 || { echo "user $u is in the image"; exit 1; }; done
Rscript -e "library(later)" >/dev/null
grep -q /run/exec/notice "$(R RHOME)/etc/Rprofile.site"
grep -q __exec_notice /etc/bash.bashrc
jupyterhub-singleuser --version
R --version | head -1
'
