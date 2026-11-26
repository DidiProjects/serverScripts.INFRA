#!/usr/bin/env bash
# The single-user side of an IDE image, in /opt/ide: run from each Dockerfile with this folder
# bind-mounted (bake named context "common"). Extra pip requirements come as arguments.
set -euo pipefail
here=$(dirname "$0")

python3 -m venv /opt/ide
/opt/ide/bin/pip install --no-cache-dir -r "$here/requirements.txt" "$@"
install -m 644 "$here/exec_guard.py" "$(/opt/ide/bin/python -c 'import sysconfig; print(sysconfig.get_path("purelib"))')/"
install -D -m 644 "$here/jupyter_server_config.py" /etc/jupyter/jupyter_server_config.py
cat "$here/notice.bashrc" >>/etc/bash.bashrc
# jupyter_core "migrates" an old IPython config by writing JUPYTER_CONFIG_DIR/migrated whenever
# the home has a ~/.ipython, which JupyterLab's kernels create in the project: the next session
# in that project then crashed on the read-only /etc/jupyter (CI, 2026-11-26). The marker
# present tells it there is nothing to do.
touch /etc/jupyter/migrated
# Packages come from the internal mirrors, in every session (plan decision 12.24).
cat >/etc/pip.conf <<'CONF'
[global]
index-url = http://pacotes:8080/pypi/root/pypi/+simple/
trusted-host = pacotes
CONF
# R, where the image has it.
if command -v R >/dev/null 2>&1; then
  cat "$here/repos.Rprofile" >>"$(R RHOME)/etc/Rprofile.site"
fi
