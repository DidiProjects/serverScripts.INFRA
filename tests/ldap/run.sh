#!/usr/bin/env bash
# Builds a fresh test directory at every start and serves it. Test-only credentials.
set -euo pipefail

base="dc=ldap,dc=goauthentik,dc=io"
admin_pw=${LDAP_ADMIN_PASSWORD:-test-admin}

rm -rf /etc/ldap/slapd.d /var/lib/ldap
install -d -o openldap -g openldap /etc/ldap/slapd.d /var/lib/ldap /run/slapd

cat >/tmp/config.ldif <<EOF
dn: cn=config
objectClass: olcGlobal
cn: config

dn: cn=schema,cn=config
objectClass: olcSchemaConfig
cn: schema

include: file:///etc/ldap/schema/core.ldif
include: file:///etc/ldap/schema/cosine.ldif
include: file:///etc/ldap/schema/nis.ldif
include: file:///etc/ldap/schema/inetorgperson.ldif

dn: cn=module{0},cn=config
objectClass: olcModuleList
cn: module{0}
olcModulePath: /usr/lib/ldap
olcModuleLoad: back_mdb

dn: olcDatabase={1}mdb,cn=config
objectClass: olcDatabaseConfig
objectClass: olcMdbConfig
olcDatabase: {1}mdb
olcDbDirectory: /var/lib/ldap
olcSuffix: $base
olcRootDN: cn=admin,$base
olcRootPW: $admin_pw
olcAccess: {0}to * by dn.exact="cn=admin,$base" manage by * read
EOF
slapadd -n 0 -F /etc/ldap/slapd.d -l /tmp/config.ldif
slapadd -n 1 -F /etc/ldap/slapd.d -l /seed.ldif
chown -R openldap:openldap /etc/ldap/slapd.d /var/lib/ldap

exec slapd -d 0 -h "ldap:///" -u openldap -g openldap -F /etc/ldap/slapd.d
