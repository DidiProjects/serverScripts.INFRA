#!/usr/bin/env bash
# After installing or deploying: checks the platform from inside the VM, as root.
#
#   sudo infra/check.sh <authentik username>
#
# Prints service names, states and counts only: no secret, no file name, no project content.
set -uo pipefail

DEPLOY_DIR=${DEPLOY_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../deploy" && pwd)}
person=${1:?usage: check.sh <authentik username>}
failures=0

ok() { echo "ok: $*"; }
bad() { echo "FAIL: $*"; failures=$((failures + 1)); }
dc() { docker compose --project-directory "$DEPLOY_DIR" "$@"; }
# deploy/.env is not sourced: values such as IDE_IMAGES are JSON, not shell.
env_value() { sed -n "s/^$1=//p" "$DEPLOY_DIR/.env" | tail -n 1; }

[ "$(id -u)" -eq 0 ] || { echo "check: run as root" >&2; exit 1; }
[ -f "$DEPLOY_DIR/.env" ] || { echo "check: no $DEPLOY_DIR/.env" >&2; exit 1; }

# 1. Every service up: running and not unhealthy, the one-shots finished with 0.
one_shots=" slurm-setup scripts-migrate "
while read -r service state health exit_code; do
  if [[ "$one_shots" == *" $service "* ]]; then
    [ "$state" = exited ] && [ "$exit_code" = 0 ] || [ "$state" = running ] \
      || bad "$service: $state (exit $exit_code)"
  elif [ "$state" != running ]; then
    bad "$service: $state"
  elif [ "$health" = unhealthy ] || [ "$health" = starting ]; then
    bad "$service: $health"
  fi
done < <(dc ps -a --format '{{.Service}} {{.State}} {{if .Health}}{{.Health}}{{else}}-{{end}} {{.ExitCode}}')
[ "$failures" -eq 0 ] && ok "every service running, none unhealthy"

# 2. The person through the LDAP outpost and sssd, as the node and the hub see them.
if entry=$(dc exec -T sssd getent passwd "$person" 2>/dev/null); then
  uid=$(cut -d: -f3 <<<"$entry")
  if [ "$uid" -ge 10000 ]; then ok "$person resolves (uid $uid)"; else bad "$person has uid $uid, below 10000"; fi
  projects=$(dc exec -T sssd id -Gn "$person" 2>/dev/null | tr ' ' '\n' | grep -c '^exec-proj-')
  ok "$person is in $projects project group(s)"
else
  bad "$person not found through sssd (ldap-outpost, ldap_bind.password, the LDAP provider)"
fi

# 3. The queue: the compute node takes jobs.
node_state=$(dc exec -T slurmctld sinfo -h -o '%T' 2>/dev/null | sort -u | tr '\n' ' ')
case "$node_state" in
  *down* | *drain* | *fail* | "") bad "compute node: ${node_state:-no answer}" ;;
  *) ok "compute node: $node_state" ;;
esac

# 4. What the edge reaches: the API and the hub.
dc exec -T edge wget -q -O /dev/null http://scripts-api:8000/healthz \
  && ok "the edge reaches the scripts-api" || bad "the edge does not reach scripts-api:8000"
dc exec -T edge wget -q -O /dev/null http://jupyterhub:8000/hub/health \
  && ok "the edge reaches the hub" || bad "the edge does not reach jupyterhub:8000"

# 5. The public address, through Pangolin, with a certificate curl trusts.
url="https://$(env_value PUBLIC_HOST):$(env_value PUBLIC_PORT)/healthz"
if curl -fsS --max-time 15 -o /dev/null "$url"; then
  ok "$url answers with a valid certificate"
else
  bad "$url (DNS, Pangolin's TCP resource, edge-tunnel or the certificate)"
fi

if [ "$failures" -eq 0 ]; then
  echo "check: all good"
else
  echo "check: $failures failure(s)"
  exit 1
fi
