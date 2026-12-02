# storage-gateway (roadmap 4.1): the scripts-api's only way to project files, each operation as
# the person (setpriv), over a Unix socket. No network. Standard library Python.
FROM python:3.13-slim@sha256:7249d5587b78209a006dc4a3b5340678f84ea729239193aa559962cd8c1fce50

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# People and project groups come from sssd (socket shared by the sssd container), as on the node.
RUN --mount=type=bind,from=shared,target=/tmp/shared \
    /tmp/shared/apt.sh libnss-sss util-linux gocryptfs fuse3 \
 && sed -i -E 's/^(passwd|group):.*/\1: files sss/' /etc/nsswitch.conf \
 && install -d -m 0755 /run/storage-gateway

COPY gateway.py ops.py quota.py /opt/storage-gateway/
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
# Root, by exception: setpriv to each person needs SETUID and SETGID, and gocryptfs (encrypted
# projects, 4.2) /dev/fuse and SYS_ADMIN (Compose drops the rest).
ENTRYPOINT ["python3", "-I", "/opt/storage-gateway/gateway.py"]
