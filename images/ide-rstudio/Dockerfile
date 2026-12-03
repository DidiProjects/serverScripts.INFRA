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
RUN --mount=type=bind,from=shared,target=/tmp/shared \
    /tmp/shared/apt.sh python3 python3-venv git ca-certificates curl \
 && for u in rstudio ubuntu; do if id "$u" >/dev/null 2>&1; then userdel --remove "$u" 2>/dev/null; fi; done

RUN --mount=type=bind,from=common,target=/tmp/ide-common \
    /tmp/ide-common/install.sh "jupyter-rsession-proxy==${RSESSION_PROXY_VERSION}"

# Session notices in RStudio (notice.Rprofile); later comes from the image's CRAN (Posit's
# binaries for this Ubuntu), named here because Rprofile.site already points R at the sessions'
# mirror, which does not exist at build time. Into the image's site library by name: Rprofile.site
# also puts a project library (~/.libs) first, which at build time would be root's home.
COPY notice.Rprofile /tmp/notice.Rprofile
RUN install2.r --error --skipinstalled -l /usr/local/lib/R/site-library -r "$CRAN" later \
 && cat /tmp/notice.Rprofile >>"$(R RHOME)/etc/Rprofile.site" \
 && rm -rf /tmp/notice.Rprofile /root/.libs

# An idle R session is never suspended (the session's end is the scripts-api's decision); file
# downloads and publishing are off.
COPY rsession.conf /etc/rstudio/rsession.conf

# Config only from the image (a ~/.jupyter in the project is never read) and no user site
# packages shadowing the server's; npm, where a person installs it, uses the internal mirror.
ENV PATH=/opt/ide/bin:$PATH \
    JUPYTER_CONFIG_DIR=/etc/jupyter \
    PYTHONNOUSERSITE=1 \
    NPM_CONFIG_REGISTRY=http://pacotes:8080/npm/
