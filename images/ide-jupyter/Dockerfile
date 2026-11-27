# JupyterLab session image. Runs inside a Slurm job through Apptainer (converted to .sif), with
# the project folder as home; packages people install go to the project, not to the image. The
# base image's "ubuntu" user is removed: a session sees no home but its project's.
ARG JUPYTERLAB_VERSION=4.6.6

# The session notice extension (decision 12.23), built once here; only its output reaches the
# image.
# JupyterLab 4.6 builds extensions only with Node ^20.19 or >=22.12; Ubuntu 24.04 ships 18.
FROM node:24-bookworm-slim@sha256:873f586f3794f52281bd039bf02c048a0be08fde619338f9941bad1eb6b34530 AS notice-extension
ARG JUPYTERLAB_VERSION
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN --mount=type=bind,from=shared,target=/tmp/shared /tmp/shared/apt.sh python3 python3-venv
RUN python3 -m venv /build && /build/bin/pip install --no-cache-dir "jupyterlab==${JUPYTERLAB_VERSION}"
# "jupyter labextension build" runs the jupyter-builder command (a dependency of JupyterLab 4.6)
# by name, so the venv must be on PATH (CI, 2026-11-26: "No such file or directory").
ENV PATH=/build/bin:$PATH
COPY session-notice /src
WORKDIR /src
RUN jlpm install && jupyter labextension build .

FROM ubuntu:24.04
ARG JUPYTERLAB_VERSION

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN --mount=type=bind,from=shared,target=/tmp/shared \
    /tmp/shared/apt.sh python3 python3-venv python3-dev build-essential git ca-certificates curl less nano \
 && userdel --remove ubuntu

RUN --mount=type=bind,from=common,target=/tmp/ide-common \
    /tmp/ide-common/install.sh "jupyterlab==${JUPYTERLAB_VERSION}"

COPY --from=notice-extension /src/labextension /opt/ide/share/jupyter/labextensions/exec-session-notice

# Notebooks run in the project's Python (~/.libs), not the server's: its own python3 kernel goes.
COPY --chmod=0755 project-kernel /opt/ide/libexec/project-kernel
COPY kernel /opt/ide/share/jupyter/kernels/projeto
COPY jupyter_server_config.py /usr/local/etc/jupyter/jupyter_server_config.py
RUN rm -rf /opt/ide/share/jupyter/kernels/python3

# Download commands off in the interface; the server side is closed by exec_guard.
COPY page_config.json /etc/jupyter/labconfig/page_config.json
COPY jupyter_lab_config.py /etc/jupyter/jupyter_lab_config.py

# Config only from the image (a ~/.jupyter in the project is never read) and no user site
# packages shadowing the server's; npm, where a person installs it, uses the internal mirror.
ENV PATH=/opt/ide/bin:$PATH \
    JUPYTER_CONFIG_DIR=/etc/jupyter \
    PYTHONNOUSERSITE=1 \
    NPM_CONFIG_REGISTRY=http://pacotes:8080/npm/
