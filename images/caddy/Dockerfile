# The edge: Caddy with the Cloudflare DNS module, for DNS-01 (the VM has no inbound port 80/443 to
# answer an HTTP challenge; Pangolin only forwards TCP to it).
FROM caddy:2.11.9-builder@sha256:cda07fe9d82728c7ac44d844306d435e98131423dc7b114f05a8a8ecfff94707 AS build
RUN xcaddy build v2.11.9 --with github.com/caddy-dns/cloudflare@v0.2.4

FROM caddy:2.11.9@sha256:4851e54a46b206517c574821bb5cc67f170d2156041e9fbc4c9193b45e84a75b
LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA
COPY --from=build /usr/bin/caddy /usr/bin/caddy
# No root: it listens on 8443 and keeps its certificates in /data (a volume of the same uid). The
# official binary carries cap_net_bind_service, which the Compose drops (cap_drop: ALL): with the
# file capability still set, exec is refused ("Operation not permitted", measured).
RUN setcap -r /usr/bin/caddy \
 && addgroup -S -g 996 caddy && adduser -S -D -H -u 996 -G caddy caddy \
 && install -d -o caddy -g caddy /data /config
COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
USER 996
EXPOSE 8443
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
