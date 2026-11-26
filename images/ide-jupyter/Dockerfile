# JupyterLab session image. Runs inside a Slurm job through Apptainer (converted to .sif), with
# the project folder as home; packages people install go to the project, not to the image. The
# base image's "ubuntu" user is removed: a session sees no home but its project's.
ARG JUPYTERLAB_VERSION=4.6.6

# The session notice extension (decision 12.23), built once here; only its output reaches the
# image.
FROM ubuntu:24.04 AS notice-extension
ARG JUPYTERLAB_VERSION
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# hadolint ignore=DL3008
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      python3 python3-venv nodejs ca-certificates \
 && rm -rf /var/lib/apt/lists/*
# Since JupyterLab 4.6, "jupyter labextension build" comes from jupyter-builder.
RUN python3 -m venv /build && /build/bin/pip install --no-cache-dir \
      "jupyterlab==${JUPYTERLAB_VERSION}" "jupyter-builder==1.3.0"
COPY session-notice /src
WORKDIR /src
RUN /build/bin/jlpm install && /build/bin/jupyter labextension build .

FROM ubuntu:24.04
ARG JUPYTERLAB_VERSION

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# hadolint ignore=DL3008
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      python3 python3-venv python3-dev build-essential git ca-certificates curl less nano \
 && rm -rf /var/lib/apt/lists/* \
 && userdel --remove ubuntu

RUN --mount=type=bind,from=common,target=/tmp/ide-common \
    /tmp/ide-common/install.sh "jupyterlab==${JUPYTERLAB_VERSION}"

COPY --from=notice-extension /src/labextension /opt/ide/share/jupyter/labextensions/exec-session-notice

# Download commands off in the interface; the server side is closed by exec_guard.
COPY page_config.json /etc/jupyter/labconfig/page_config.json
COPY jupyter_lab_config.py /etc/jupyter/jupyter_lab_config.py

# Config only from the image (a ~/.jupyter in the project is never read) and no user site
# packages shadowing the server's.
ENV PATH=/opt/ide/bin:$PATH \
    JUPYTER_CONFIG_DIR=/etc/jupyter \
    PYTHONNOUSERSITE=1
