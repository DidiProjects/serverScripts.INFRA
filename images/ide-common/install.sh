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
