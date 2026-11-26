# JupyterLab session image. Runs inside a Slurm job through Apptainer (converted to .sif), with
# the project folder as home; packages people install go to the project, not to the image. The
# base image's "ubuntu" user is removed: a session sees no home but its project's.
FROM ubuntu:24.04

ARG JUPYTERLAB_VERSION=4.6.6

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Ubuntu's security mirror fails mid-sync now and then ("Mirror sync in progress", CI
# 2026-11-26): apt-get update is retried.
# hadolint ignore=DL3008
RUN for _ in 1 2 3 4 5; do apt-get update && break; sleep 20; done \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      python3 python3-venv python3-dev build-essential git ca-certificates curl less nano \
 && rm -rf /var/lib/apt/lists/* \
 && userdel --remove ubuntu

# "common" is a bake named context, not a stage.
# hadolint ignore=DL3022
COPY --from=common requirements.txt /tmp/ide-requirements.txt
RUN python3 -m venv /opt/ide \
 && /opt/ide/bin/pip install --no-cache-dir -r /tmp/ide-requirements.txt "jupyterlab==${JUPYTERLAB_VERSION}" \
 && rm /tmp/ide-requirements.txt

ENV PATH=/opt/ide/bin:$PATH
