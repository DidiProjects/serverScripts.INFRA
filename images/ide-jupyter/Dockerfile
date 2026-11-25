# JupyterLab session image. Runs inside a Slurm job through Apptainer (converted to .sif), with
# the project folder as home; packages people install go to the project, not to the image. The
# base image's "ubuntu" user is removed: a session sees no home but its project's.
# jupyterhub here must match the hub's major version: the single-user server talks to it.
FROM ubuntu:24.04

ARG JUPYTERLAB_VERSION=4.6.6
ARG JUPYTERHUB_VERSION=5.5.5
ARG BATCHSPAWNER_VERSION=1.3.0

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# hadolint ignore=DL3008
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      python3 python3-venv python3-dev build-essential git ca-certificates curl less nano \
 && rm -rf /var/lib/apt/lists/*  && userdel --remove ubuntu

RUN python3 -m venv /opt/ide \
 && /opt/ide/bin/pip install --no-cache-dir \
      "jupyterlab==${JUPYTERLAB_VERSION}" "jupyterhub==${JUPYTERHUB_VERSION}" \
      "batchspawner==${BATCHSPAWNER_VERSION}"

ENV PATH=/opt/ide/bin:$PATH
