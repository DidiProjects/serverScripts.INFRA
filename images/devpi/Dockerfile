# PyPI mirror for the sessions (plan decision 12.24): devpi-server's root/pypi index caches what
# sessions install. Behind pkg-proxy (nginx), never reached by sessions directly.
FROM python:3.13-slim@sha256:7249d5587b78209a006dc4a3b5340678f84ea729239193aa559962cd8c1fce50

ARG DEVPI_SERVER_VERSION=6.21.0

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

RUN pip install --no-cache-dir "devpi-server==${DEVPI_SERVER_VERSION}" \
 && useradd --system --uid 995 --home-dir /var/lib/devpi devpi \
 && install -d -o devpi -g devpi /var/lib/devpi

COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
USER devpi
EXPOSE 3141
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
