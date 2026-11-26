# VS Code session image: code-server behind the single-user server, through jupyter-server-proxy,
# on a Unix socket. Never a TCP port: sessions share the node's network, and code-server runs
# with --auth none behind the hub. Runs inside a Slurm job through Apptainer, with the project
# folder as home.
FROM rocker/r-ver:4.6.2@sha256:b344cf44c8cfb787d9e091cb88a9694fbc771e7600edaa7b545030babfc05bf3

ARG CODE_SERVER_VERSION=4.146.0
ARG CODE_SERVER_SHA256=e4825ae7afb441dfa63a4f579c121569de7c7958d2f35c3d18d803c8a3c7018f

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN --mount=type=bind,from=shared,target=/tmp/shared \
    /tmp/shared/apt.sh python3 python3-venv python3-dev build-essential git ca-certificates curl less nano \
 && curl -fsSL -o /tmp/code-server.deb \
      "https://github.com/coder/code-server/releases/download/v${CODE_SERVER_VERSION}/code-server_${CODE_SERVER_VERSION}_amd64.deb" \
 && echo "${CODE_SERVER_SHA256}  /tmp/code-server.deb" | sha256sum -c - \
 && /tmp/shared/apt.sh /tmp/code-server.deb \
 && rm -f /tmp/code-server.deb \
 && for u in rstudio ubuntu; do if id "$u" >/dev/null 2>&1; then userdel --remove "$u" 2>/dev/null; fi; done

RUN --mount=type=bind,from=common,target=/tmp/ide-common /tmp/ide-common/install.sh

# Built-in, so it loads for every person and cannot be uninstalled from the project.
COPY session-notice /usr/lib/code-server/lib/vscode/extensions/exec-session-notice

# Next to the shared /etc/jupyter config, which it adds to.
COPY jupyter_server_config.py /usr/local/etc/jupyter/jupyter_server_config.py

# Config only from the image (a ~/.jupyter in the project is never read) and no user site
# packages shadowing the server's; npm, where a person installs it, uses the internal mirror.
ENV PATH=/opt/ide/bin:$PATH \
    JUPYTER_CONFIG_DIR=/etc/jupyter \
    PYTHONNOUSERSITE=1 \
    NPM_CONFIG_REGISTRY=http://pacotes:8080/npm/
