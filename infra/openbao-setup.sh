#!/usr/bin/env bash
# Once, after the platform first comes up (docs/OPERACAO.md): initializes OpenBao, enables the
# projects' key store and the scripts-api's AppRole, and revokes the root token.
#
#   sudo infra/openbao-setup.sh
#
# The unseal key is printed once, for the operator to keep in a password manager: it is never
# written to the server (like the LUKS passphrase, decision 12.19). The AppRole's secret id goes
# to the secrets folder, for the scripts-api.
set -euo pipefail

EXEC_ROOT=${EXEC_ROOT:-/srv/exec}
DEPLOY_DIR=${DEPLOY_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../deploy" && pwd)}
bao() { docker compose --project-directory "$DEPLOY_DIR" exec -T -e BAO_ADDR=http://127.0.0.1:8200 openbao bao "$@"; }
die() { echo "openbao-setup: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root"
if bao status -format=json | grep -q '"initialized": true'; then
  die "OpenBao is already initialized"
fi

init=$(bao operator init -key-shares=1 -key-threshold=1 -format=json)
unseal_key=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["unseal_keys_b64"][0])' <<<"$init")
root_token=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["root_token"])' <<<"$init")
unset init
# bao reads an unseal key only from a terminal or its arguments: a shell inside the openbao
# container reads it from stdin and hands it over there, where no job or session can see it.
printf '%s\n' "$unseal_key" | docker compose --project-directory "$DEPLOY_DIR" exec -T openbao \
  sh -c 'read -r key; exec bao operator unseal -address=http://127.0.0.1:8200 "$key"' >/dev/null

# The root token only for these steps, never on a command line: BAO_TOKEN through the environment
# of the exec.
root() { docker compose --project-directory "$DEPLOY_DIR" exec -T -e BAO_ADDR=http://127.0.0.1:8200 \
  -e BAO_TOKEN="$root_token" openbao bao "$@"; }
root secrets enable -path=exec-keys -version=2 kv >/dev/null
root auth enable approle >/dev/null
root policy write scripts-api /etc/openbao/scripts-api.hcl >/dev/null
root write auth/approle/role/scripts-api token_policies=scripts-api token_ttl=1h token_max_ttl=4h \
  secret_id_ttl=0 secret_id_num_uses=0 >/dev/null
role_id=$(root read -field=role_id auth/approle/role/scripts-api/role-id)
umask 0377
root write -f -field=secret_id auth/approle/role/scripts-api/secret-id >"$EXEC_ROOT/secrets/openbao_secret_id"
# The scripts-api (uid 10001) reads it through exec-secrets, as every secret (infra/unlock.sh).
chown root:9990 "$EXEC_ROOT/secrets/openbao_secret_id"
chmod 0440 "$EXEC_ROOT/secrets/openbao_secret_id"
root token revoke -self >/dev/null
unset root_token

cat <<MSG
OpenBao initialized.

  Unseal key (save it in the password manager now; it is not stored anywhere):
    $unseal_key

  In deploy/.env:  OPENBAO_ROLE_ID=$role_id
  The AppRole secret id is in $EXEC_ROOT/secrets/openbao_secret_id.

After every reboot, infra/unlock.sh asks for the unseal key.
MSG
