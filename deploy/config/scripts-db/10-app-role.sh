#!/bin/sh
# First start of scripts-db only (docker-entrypoint-initdb.d): the role the scripts-api and the
# worker connect as. It owns nothing; the API's migrations grant it what each table allows.
set -eu
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
  -v password="$(cat /run/secrets/scripts_db_app_password)" <<'SQL'
CREATE ROLE scripts_app LOGIN PASSWORD :'password';
GRANT CONNECT ON DATABASE scripts TO scripts_app;
GRANT USAGE ON SCHEMA public TO scripts_app;
SQL
