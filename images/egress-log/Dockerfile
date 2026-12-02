# Collector of the egress layer's records (roadmap 3.5): pkg-proxy and egress-proxy log to its Unix
# sockets, it posts signed batches to the scripts-api's POST /internal/egress/events. Standard
# library only.
FROM python:3.13-slim@sha256:7249d5587b78209a006dc4a3b5340678f84ea729239193aa559962cd8c1fce50

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

# The sockets' folder is a named volume shared with the proxies; Docker seeds it from here, owner
# included, so the collector creates its sockets as its own user.
RUN useradd --system --uid 994 --no-create-home egress-log \
 && install -d -o egress-log -g egress-log -m 0755 /run/egress-log

COPY egress_log.py /opt/egress-log/egress_log.py
ENV PYTHONUNBUFFERED=1
# Starts as root only to read the HMAC secret (root, 0400 on the VM), then becomes uid 994.
ENTRYPOINT ["python3", "/opt/egress-log/egress_log.py"]
