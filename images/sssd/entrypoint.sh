#!/usr/bin/env bash
# Renders sssd.conf from deploy/config/sssd.conf.tmpl and runs sssd in the foreground. The bind
# password comes from the Compose secret ldap_bind_password; the rendered file is 0600, as sssd
# requires, and lives only inside this container.
set -euo pipefail

: "${LDAP_URI:?}" "${LDAP_BASE_DN:?}" "${LDAP_BIND_DN:?}"
export LDAP_USER_OBJECT_CLASS=${LDAP_USER_OBJECT_CLASS:-user}
export LDAP_GROUP_OBJECT_CLASS=${LDAP_GROUP_OBJECT_CLASS:-group}
LDAP_BIND_PASSWORD=$(</run/secrets/ldap_bind_password)
export LDAP_BIND_PASSWORD

install -d -m 0711 /etc/sssd
# shellcheck disable=SC2016  # the names are for envsubst, not for the shell
envsubst '${LDAP_URI} ${LDAP_BASE_DN} ${LDAP_BIND_DN} ${LDAP_BIND_PASSWORD} ${LDAP_USER_OBJECT_CLASS} ${LDAP_GROUP_OBJECT_CLASS}' \
  </etc/sssd-templates/sssd.conf.tmpl >/etc/sssd/sssd.conf
unset LDAP_BIND_PASSWORD
chmod 0600 /etc/sssd/sssd.conf

# Stale sockets from a previous run would make clients talk to nothing.
rm -f /var/lib/sss/pipes/nss /var/lib/sss/pipes/private/*
# sssd is PID 1 here, so a pidfile left by a run that was killed (the VM shutting down gives it
# 10 s) names PID 1 again, which is alive: sssd refused to start, in a loop, after every reboot.
rm -f /run/sssd.pid
install -d -m 0755 /var/lib/sss/pipes /var/lib/sss/mc
install -d -m 0700 /var/lib/sss/pipes/private

exec sssd -i --logger=stderr
