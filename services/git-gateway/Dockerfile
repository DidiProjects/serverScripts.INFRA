# git-gateway (roadmap 3.3): Git for the sessions, only with their project's linked repositories,
# through a mirror per project; the platform's GitHub credential stays here. Standard library
# Python and git.
FROM python:3.13-slim@sha256:7249d5587b78209a006dc4a3b5340678f84ea729239193aa559962cd8c1fce50

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN --mount=type=bind,from=shared,target=/tmp/shared \
    /tmp/shared/apt.sh git openssl \
 && useradd --system --uid 993 --home-dir /var/lib/git-gateway git-gateway \
 && install -d -o git-gateway -g git-gateway -m 0750 /var/lib/git-gateway

COPY gateway.py upstream.py /opt/git-gateway/
COPY --chmod=0755 hooks/pre-receive /opt/git-gateway/hooks/pre-receive
ENV PYTHONUNBUFFERED=1 \
    HOME=/var/lib/git-gateway
EXPOSE 8082 8083
# Starts as root only to read its secrets (root, 0400 on the VM), then becomes uid 993.
ENTRYPOINT ["python3", "/opt/git-gateway/gateway.py"]
