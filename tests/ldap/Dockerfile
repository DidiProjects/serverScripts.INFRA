# Test stand-in for authentik's LDAP outpost: same base DN, ou=users / ou=groups, member DNs.
# Only the object classes differ (OpenLDAP has no "user"/"group" classes), which sssd takes as
# LDAP_USER_OBJECT_CLASS / LDAP_GROUP_OBJECT_CLASS.
FROM debian:12-slim

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Built by Compose, outside bake, so without images/shared/apt.sh: the same retry of the whole
# unit against mirrors caught mid-sync.
# hadolint ignore=DL3008
RUN echo "slapd slapd/no_configuration boolean true" | debconf-set-selections \
 && for attempt in 1 2 3 4 5; do \
      apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends slapd ldap-utils \
        && break; \
      [ "$attempt" = 5 ] && exit 1; sleep 30; \
    done \
 && rm -rf /var/lib/apt/lists/*

COPY seed.ldif /seed.ldif
COPY --chmod=0755 run.sh /run.sh
EXPOSE 389
CMD ["/run.sh"]
