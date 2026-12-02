# Terminal session image (docs/plano/UX-SERVIDOR.md, 4.1): only the command line, for long scripts
# without an IDE. ttyd behind the single-user server, through jupyter-server-proxy, on a Unix
# socket: never a TCP port (sessions share the node's network), and no login of its own (the hub
# authenticates). The shell runs inside tmux, so closing the tab does not stop a running script.
# Runs inside a Slurm job through Apptainer, with the project folder as home.
FROM rocker/r-ver:4.6.2@sha256:b344cf44c8cfb787d9e091cb88a9694fbc771e7600edaa7b545030babfc05bf3

ARG TTYD_VERSION=1.7.7
ARG TTYD_SHA256=8a217c968aba172e0dbf3f34447218dc015bc4d5e59bf51db2f2cd12b7be4f55

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN --mount=type=bind,from=shared,target=/tmp/shared \
    /tmp/shared/apt.sh python3 python3-venv python3-dev build-essential git ca-certificates curl less nano tmux \
 && curl -fsSL -o /usr/local/bin/ttyd \
      "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/ttyd.x86_64" \
 && echo "${TTYD_SHA256}  /usr/local/bin/ttyd" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/ttyd \
 && for u in rstudio ubuntu; do if id "$u" >/dev/null 2>&1; then userdel --remove "$u" 2>/dev/null; fi; done

RUN --mount=type=bind,from=common,target=/tmp/ide-common /tmp/ide-common/install.sh

COPY tmux.conf /etc/tmux.conf

# Next to the shared /etc/jupyter config, which it adds to.
COPY jupyter_server_config.py /usr/local/etc/jupyter/jupyter_server_config.py

# Config only from the image (a ~/.jupyter in the project is never read) and no user site
# packages shadowing the server's; npm, where a person installs it, uses the internal mirror.
ENV PATH=/opt/ide/bin:$PATH \
    JUPYTER_CONFIG_DIR=/etc/jupyter \
    PYTHONNOUSERSITE=1 \
    NPM_CONFIG_REGISTRY=http://pacotes:8080/npm/
