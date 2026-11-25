# sssd for the platform: reads people and project groups from LDAP (authentik's outpost in
# production) and answers NSS lookups for the other containers through the socket in the shared
# volume /var/lib/sss/pipes. No PAM: nobody logs in with a password anywhere in the VM.
FROM ubuntu:24.04

LABEL org.opencontainers.image.source=https://github.com/DidiProjects/serverScripts.INFRA

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# hadolint ignore=DL3008
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      sssd-ldap sssd-tools ldap-utils gettext-base ca-certificates \
 && rm -rf /var/lib/apt/lists/*

COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
