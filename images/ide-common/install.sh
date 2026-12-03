#!/usr/bin/env bash
# The single-user side of an IDE image, in /opt/ide: run from each Dockerfile with this folder
# bind-mounted (bake named context "common"). Extra pip requirements come as arguments.
set -euo pipefail
here=$(dirname "$0")

# Node.js in every session (decided 2026-12-03): the LTS line, pinned. Bump both together from
# https://nodejs.org/dist/<version>/SHASUMS256.txt.
NODE_VERSION=v26.14.0
NODE_SHA256=a7fa9204c3f21869de0e3e6658ad8fbd119ade99de373d5791c3b72a7f34341c
node_tgz=/tmp/node-$NODE_VERSION-linux-x64.tar.gz
curl -fsSL -o "$node_tgz" "https://nodejs.org/dist/$NODE_VERSION/node-$NODE_VERSION-linux-x64.tar.gz"
echo "$NODE_SHA256  $node_tgz" | sha256sum -c -
mkdir -p /opt/node
tar -xzf "$node_tgz" -C /opt/node --strip-components=1
rm "$node_tgz"
for bin in node npm npx corepack; do ln -sf "/opt/node/bin/$bin" "/usr/local/bin/$bin"; done

python3 -m venv /opt/ide
/opt/ide/bin/pip install --no-cache-dir -r "$here/requirements.txt" "$@"
purelib=$(/opt/ide/bin/python -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
install -m 644 "$here/exec_guard.py" "$here/exec_checkpoints.py" "$purelib/"
install -D -m 644 "$here/jupyter_server_config.py" /etc/jupyter/jupyter_server_config.py
cat "$here/notice.bashrc" "$here/libs.bashrc" >>/etc/bash.bashrc
# Packages a project installs live in it, under ~/.libs (plan 5.3); exec-prep installs a
# session's list there before it opens (roadmap 3.6).
install -D -m 755 "$here/project-venv" /opt/ide/libexec/project-venv
install -D -m 644 "$here/exec_prep.py" /opt/ide/libexec/exec_prep.py
# Git straight to the remote, the person's own credentials cached in memory (gitconfig).
install -m 644 "$here/gitconfig" /etc/gitconfig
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
  cat "$here/repos.Rprofile" "$here/libs.Rprofile" >>"$(R RHOME)/etc/Rprofile.site"
  # shellcheck disable=SC2016  # expanded by R at startup, not here
  echo 'R_LIBS_USER=${HOME}/.libs/r/%v' >>"$(R RHOME)/etc/Renviron.site"
fi
