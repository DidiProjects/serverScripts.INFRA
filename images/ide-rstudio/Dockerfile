# RStudio session image: RStudio Server (open source) behind the single-user server, through
# jupyter-rsession-proxy, which starts rserver as the person on a Unix socket. Never a TCP port:
# sessions share the node's network, and rserver runs with --auth-none behind the hub.
# Runs inside a Slurm job through Apptainer, with the project folder as home.
FROM rocker/rstudio:4.6.2@sha256:ab667f419a10edc60f95da38149644d6f9eea266216b51dcce1d4df9e36dfcd6

ARG RSESSION_PROXY_VERSION=2.5.1

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# rocker's "rstudio" user and the base "ubuntu" user are removed: a session sees no home but its
# project's.
# rocker images are pinned by digest and age: their packages are brought up to date here (Trivy,
# 2026-11-26: 89 fixed critical CVEs in linux-libc-dev of rocker/rstudio 4.5.2, digest-pinned).
# Ubuntu's security mirror fails mid-sync now and then ("Mirror sync in progress", CI
# 2026-11-26): apt-get update is retried.
# hadolint ignore=DL3008
RUN for _ in 1 2 3 4 5; do apt-get update && break; sleep 20; done \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 python3-venv \
 && rm -rf /var/lib/apt/lists/* \
 && for u in rstudio ubuntu; do if id "$u" >/dev/null 2>&1; then userdel --remove "$u" 2>/dev/null; fi; done

RUN --mount=type=bind,from=common,target=/tmp/ide-common \
    /tmp/ide-common/install.sh "jupyter-rsession-proxy==${RSESSION_PROXY_VERSION}"

# Session notices in RStudio (notice.Rprofile); later comes from the image's dated CRAN snapshot.
COPY notice.Rprofile /tmp/notice.Rprofile
RUN install2.r --error --skipinstalled later \
 && cat /tmp/notice.Rprofile >>"$(R RHOME)/etc/Rprofile.site" \
 && rm /tmp/notice.Rprofile

# An idle R session is never suspended (the session's end is the scripts-api's decision); file
# downloads and publishing are off.
COPY rsession.conf /etc/rstudio/rsession.conf

# Config only from the image (a ~/.jupyter in the project is never read) and no user site
# packages shadowing the server's.
ENV PATH=/opt/ide/bin:$PATH \
    JUPYTER_CONFIG_DIR=/etc/jupyter \
    PYTHONNOUSERSITE=1
