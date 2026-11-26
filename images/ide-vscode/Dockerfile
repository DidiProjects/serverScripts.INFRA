# VS Code session image: code-server behind the single-user server, through jupyter-server-proxy,
# on a Unix socket. Never a TCP port: sessions share the node's network, and code-server runs
# with --auth none behind the hub. Runs inside a Slurm job through Apptainer, with the project
# folder as home.
FROM rocker/r-ver:4.6.2@sha256:b344cf44c8cfb787d9e091cb88a9694fbc771e7600edaa7b545030babfc05bf3

ARG CODE_SERVER_VERSION=4.146.0
ARG CODE_SERVER_SHA256=e4825ae7afb441dfa63a4f579c121569de7c7958d2f35c3d18d803c8a3c7018f

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# rocker images are pinned by digest and age: their packages are brought up to date here (Trivy,
# 2026-11-26: fixed critical CVEs in linux-libc-dev of the rocker images).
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

# "common" is a bake named context, not a stage.
# hadolint ignore=DL3022
COPY --from=common requirements.txt /tmp/ide-requirements.txt
RUN python3 -m venv /opt/ide \
 && /opt/ide/bin/pip install --no-cache-dir -r /tmp/ide-requirements.txt \
 && rm /tmp/ide-requirements.txt

COPY jupyter_server_config.py /etc/jupyter/jupyter_server_config.py

ENV PATH=/opt/ide/bin:$PATH
