# VS Code session image: code-server behind the single-user server, through jupyter-server-proxy,
# on a Unix socket. Never a TCP port: sessions share the node's network, and code-server runs
# with --auth none behind the hub. Runs inside a Slurm job through Apptainer, with the project
# folder as home.
FROM rocker/r-ver:4.5.2@sha256:fd4ccdd3a4a6f7ef805e2daeee2a0fe3bf126bc231f36351223baecf5a595a4c

ARG CODE_SERVER_VERSION=4.145.2
ARG CODE_SERVER_SHA256=7eddbdeaab34380bde3ac3bbadce58fe2f5722c4877f331ea593ae797c2517e1

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# rocker images are pinned by digest and age: their packages are brought up to date here (Trivy,
# 2026-11-26: fixed critical CVEs in linux-libc-dev of the rocker 4.5.2 images).
# Ubuntu's security mirror fails mid-sync now and then ("Mirror sync in progress", CI
# 2026-11-26): apt-get update is retried.
# hadolint ignore=DL3008
RUN for _ in 1 2 3 4 5; do apt-get update && break; sleep 20; done \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      python3 python3-venv python3-dev build-essential git ca-certificates curl less nano \
 && curl -fsSL -o /tmp/code-server.deb \
      "https://github.com/coder/code-server/releases/download/v${CODE_SERVER_VERSION}/code-server_${CODE_SERVER_VERSION}_amd64.deb" \
 && echo "${CODE_SERVER_SHA256}  /tmp/code-server.deb" | sha256sum -c - \
 && apt-get install -y --no-install-recommends /tmp/code-server.deb \
 && rm -rf /tmp/code-server.deb /var/lib/apt/lists/* \
 && for u in rstudio ubuntu; do if id "$u" >/dev/null 2>&1; then userdel --remove "$u" 2>/dev/null; fi; done

RUN --mount=type=bind,from=common,target=/tmp/ide-common /tmp/ide-common/install.sh

# Built-in, so it loads for every person and cannot be uninstalled from the project.
COPY session-notice /usr/lib/code-server/lib/vscode/extensions/exec-session-notice

# Next to the shared /etc/jupyter config, which it adds to.
COPY jupyter_server_config.py /usr/local/etc/jupyter/jupyter_server_config.py

# Config only from the image (a ~/.jupyter in the project is never read) and no user site
# packages shadowing the server's.
ENV PATH=/opt/ide/bin:$PATH \
    JUPYTER_CONFIG_DIR=/etc/jupyter \
    PYTHONNOUSERSITE=1
