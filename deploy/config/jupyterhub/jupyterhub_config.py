# JupyterHub for the exec platform. Each IDE session is a named server (name = project slug)
# that batchspawner turns into a Slurm job submitted as the person. The scripts-api creates and
# stops servers through the hub API; it owns the rules (lock, schedule, inactivity), the hub only
# carries them out.
import os
import re
from pathlib import Path

from batchspawner import SlurmSpawner
from traitlets import Unicode

c = get_config()  # noqa: F821  (provided by JupyterHub when it loads this file)

c.JupyterHub.bind_url = "http://0.0.0.0:8000"
c.JupyterHub.hub_bind_url = "http://0.0.0.0:8081"
# Sessions on the compute node reach the hub by its service name on compute_net.
c.JupyterHub.hub_connect_url = "http://jupyterhub:8081"
c.JupyterHub.db_url = "sqlite:////srv/jupyterhub/jupyterhub.sqlite"
c.JupyterHub.cookie_secret_file = "/srv/jupyterhub/cookie_secret"

c.JupyterHub.allow_named_servers = True
# Plan 5.6.1: at most 2 sessions at once per person (each in a different project).
c.JupyterHub.named_server_limit_per_user = 2
# No idle culler: inactivity is decided by the scripts-api (plan 5.5), which stops servers itself.

# --- Who can call the hub API ------------------------------------------------------------------
c.JupyterHub.services = [
    {"name": "scripts-api", "api_token": Path("/run/secrets/hub_api_token").read_text().strip()},
]
c.JupyterHub.load_roles = [
    {
        "name": "scripts-api",
        "services": ["scripts-api"],
        # admin:server_state: batchspawner's job id, which the API follows the session by.
        "scopes": [
            "admin:users", "admin:servers", "admin:server_state", "read:users", "read:servers", "servers",
        ],
    },
]

# --- People ------------------------------------------------------------------------------------
if os.environ.get("HUB_AUTHENTICATOR", "oidc") == "oidc":
    # authentik, same provider family as the portal; MFA is enforced there.
    c.JupyterHub.authenticator_class = "generic-oauth"
    c.GenericOAuthenticator.client_id = os.environ["OIDC_CLIENT_ID"]
    c.GenericOAuthenticator.client_secret = Path("/run/secrets/hub_oidc_secret").read_text().strip()
    c.GenericOAuthenticator.oauth_callback_url = os.environ["OIDC_CALLBACK_URL"]
    c.GenericOAuthenticator.authorize_url = os.environ["OIDC_AUTHORIZE_URL"]
    c.GenericOAuthenticator.token_url = os.environ["OIDC_TOKEN_URL"]
    c.GenericOAuthenticator.userdata_url = os.environ["OIDC_USERINFO_URL"]
    c.GenericOAuthenticator.scope = ["openid", "profile", "email"]
    c.GenericOAuthenticator.username_claim = "preferred_username"
    # Users are created by the scripts-api; login only opens servers that already exist.
    c.GenericOAuthenticator.allow_existing_users = True
    # Straight to authentik, as the portal does: the hub's own page with a lone "Sign in with
    # OAuth 2.0" button was a step with nothing to choose (production, 2026-12-03).
    c.GenericOAuthenticator.auto_login = True
    c.GenericOAuthenticator.login_service = "trem"
else:
    # Tests: no logins at all, everything goes through the API token.
    c.JupyterHub.authenticator_class = "null"

# The error page says what a 403 on one's own session means and how to switch accounts.
c.JupyterHub.template_paths = ["/etc/jupyterhub/templates"]


# --- Sessions as Slurm jobs ----------------------------------------------------------------------
# user_options come from the scripts-api, but they end up in a batch script: every value is
# checked against a strict shape here, so nothing reaching the hub can inject shell.
_NAME = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
# IDEs with an image in /srv/exec/images (ide-<name>.sif), and the page each one opens on.
_IDES = {"jupyter": "/lab", "rstudio": "/rstudio/", "vscode": "/vscode/", "terminal": "/terminal/"}
_TIME = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?$")


def _int(options, key, low, high):
    value = options.get(key)
    if not isinstance(value, int) or isinstance(value, bool) or not low <= value <= high:
        raise ValueError(f"user_options.{key} must be an integer in [{low}, {high}]")
    return value


def _minutes(options, key, high_hours):
    # The scripts-api sends hours as a number, fractions included (1.5); Slurm's --time takes
    # minutes. An integer-only check here refused every session the API sent (2026-12-02: "hub
    # refused a session" on the VM's first try).
    value = options.get(key)
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0 < value <= high_hours:
        raise ValueError(f"user_options.{key} must be a number of hours in (0, {high_hours}]")
    return max(1, round(value * 60))


def _name(options, key, required=True):
    value = options.get(key)
    if value is None and not required:
        return ""
    if not isinstance(value, str) or not _NAME.match(value):
        raise ValueError(f"user_options.{key} must match {_NAME.pattern}")
    return value


class ExecSpawner(SlurmSpawner):
    """Maps the scripts-api's user_options onto the batchspawner request fields."""

    # batchspawner hands every req_* trait to the template; begin is ours (scheduled start).
    req_begin = Unicode("", help="Slurm --begin for a scheduled session").tag(config=True)
    req_ide = Unicode("", help="IDE image name: /srv/exec/images/ide-<ide>.sif").tag(config=True)
    req_output = Unicode("/dev/null", help="Slurm --output of the session job").tag(config=True)
    req_project = Unicode("", help="Project slug: the named server's name").tag(config=True)

    async def start(self):
        o = self.user_options or {}
        if o.get("ide") not in _IDES:
            raise ValueError(f"user_options.ide must be one of {sorted(_IDES)}")
        self.req_ide = o["ide"]
        self.default_url = _IDES[o["ide"]]
        # The named server is the project; its folder becomes the session's home.
        if not _NAME.match(self.name or ""):
            raise ValueError(f"server name (project) must match {_NAME.pattern}")
        self.req_project = self.name
        # Internet: only for projects the admin opened (plan decision 12.24); the API decides.
        internet = o.get("internet", False)
        if not isinstance(internet, bool):
            raise ValueError("user_options.internet must be true or false")
        self.req_partition = "ide-net" if internet else "ide"
        self.req_nprocs = str(_int(o, "cpus", 1, 64))
        # No memory option: each core carries a fixed share, set by the partition (decision 12.22).
        if "memory_mb" in o:
            raise ValueError("user_options.memory_mb is not accepted: memory follows the cores")
        # The API's ceiling (sessions schema: hours <= 48); the admin's limits are the API's.
        self.req_runtime = str(_minutes(o, "hours", 48))
        self.req_qos = _name(o, "qos")
        self.req_account = _name(o, "account")
        self.req_reservation = _name(o, "reservation", required=False)
        begin = o.get("begin", "")
        if begin and not (isinstance(begin, str) and _TIME.match(begin)):
            raise ValueError("user_options.begin must be YYYY-MM-DDTHH:MM[:SS]")
        self.req_begin = begin
        return await super().start()


c.JupyterHub.spawner_class = ExecSpawner
# The hub runs as root inside its container and submits as the person; runuser takes the
# primary group and supplementary groups (the project groups) from NSS (sssd).
c.ExecSpawner.exec_prefix = "runuser -u {username} --"
c.ExecSpawner.batch_script = r"""#!/bin/bash
#SBATCH --partition={{partition}}
#SBATCH --qos={{qos}}
#SBATCH --account={{account}}
#SBATCH --cpus-per-task={{nprocs}}
#SBATCH --time={{runtime}}
#SBATCH --job-name=sess-{{username}}
#SBATCH --output={{output}}
#SBATCH --chdir=/tmp
{% if reservation %}#SBATCH --reservation={{reservation}}
{% endif %}{% if begin %}#SBATCH --begin={{begin}}
{% endif %}
set -euo pipefail
{{prologue}}
# The IDE runs in its image through Apptainer: --containall keeps the node's filesystem, /srv,
# /run/munge and the Slurm binaries out of the session. Only the hub's variables go in, so the
# single-user server can register with the hub and nothing else of the node leaks.
project_dir=/srv/exec/projects/{{project}}
if [ ! -d "$project_dir" ]; then
  echo "project folder missing: {{project}}" >&2
  exit 1
fi
# An encrypted project (roadmap 4.2) is the plaintext the node's Prolog opened for this job; the
# ciphertext is never the session's home.
if [ -f "$project_dir/gocryptfs.conf" ]; then
  project_dir=/srv/exec/mnt/$SLURM_JOB_ID
  mountpoint -q "$project_dir" || { echo "project not opened for this job" >&2; exit 1; }
fi
# Files made in the session belong to the project group (setgid folder) and stay closed to others.
umask 0007
# APPTAINERENV_<name> survives --cleanenv as <name>; an --env-file would be evaluated as shell,
# and values like ["access:servers!user=ana"] break it (CI, 2026-11-25).
for var in $(compgen -e | grep -E '^(JUPYTERHUB_|JPY_)'); do
  export "APPTAINERENV_${var}=${!var}"
done
# End-of-session and inactivity notices (decision 12.23), read by the IDE at /run/exec/notice:
# the node's Prolog makes the folder and slurmd's entrypoint writes it as root from Slurm's view
# of this job, so the person never talks to Slurm (roadmap 3.1).
notice_bind=()
if [ -d "/run/exec-notice/$SLURM_JOB_ID" ]; then
  notice_bind=(--bind "/run/exec-notice/$SLURM_JOB_ID:/run/exec:ro")
fi
# Internet sessions (partition ide-net) go out through the egress-proxy, which the node's
# firewall opens to this job only; everything else stays as for any session. The proxy knows the
# job by the token the node's Prolog left for it, so its records reach the API per session.
{% if partition == "ide-net" %}proxy_token=$(cat "/run/exec-notice/$SLURM_JOB_ID/token" 2>/dev/null || true)
for var in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
  export "APPTAINERENV_${var}=http://job$SLURM_JOB_ID:$proxy_token@egress-proxy:3128"
done
export APPTAINERENV_NO_PROXY=pacotes,git-gateway,jupyterhub,localhost,127.0.0.1 APPTAINERENV_no_proxy=pacotes,git-gateway,jupyterhub,localhost,127.0.0.1
{% endif %}# The project folder is the only host path in the session. The IDEs' own files (caches,
# settings, history, the project's library .libs) go to its .ide folder, which is home; the
# person's files stay at the project's top, where the IDE opens (EXEC_PROJECT_DIR).
mkdir -p "$project_dir/.ide"
# Jupyter makes its runtime folder (~/.local/share/jupyter/runtime) 0700: in the shared .ide it was
# the first member's alone, and every other member's server then died on start, in every IDE
# (production, 2026-12-03: hub 500 "Exception is not set", or "never showed up"). It goes to the
# session's own /tmp, which --containall makes private to this job.
export APPTAINERENV_JUPYTER_RUNTIME_DIR=/tmp/jupyter-runtime
export APPTAINERENV_EXEC_PROJECT_DIR=/home/{{project}}
# --cleanenv drops SHELL, and JupyterLab's terminal then ran /bin/sh: no /etc/bash.bashrc, so no
# session notices, per-person history or completion (production, 2026-12-03).
export APPTAINERENV_SHELL=/bin/bash
# What sizes itself by the machine sees the VM's cores (R's detectCores() said 16 in a 2-core
# session, production 2026-12-03): OpenMP, BLAS and R's mclapply then start 16 threads or workers
# on the session's cores and run slower. They read these, so they get the cores asked for.
for var in OMP_NUM_THREADS OPENBLAS_NUM_THREADS MKL_NUM_THREADS NUMEXPR_MAX_THREADS VECLIB_MAXIMUM_THREADS MC_CORES; do
  export "APPTAINERENV_${var}={{nprocs}}"
done
apptainer exec --containall --cleanenv \
  --bind "$project_dir:/home/{{project}}" --home "$project_dir/.ide:/home/{{project}}/.ide" \
  --pwd /home/{{project}} "${notice_bind[@]}" /srv/exec/images/ide-{{ide}}.sif {{cmd}}
{{epilogue}}
"""
# The IDE listens on the node's network so the hub's proxy reaches it at exec-node:<port>.
c.ExecSpawner.ip = "0.0.0.0"
# IDE logs can carry file names, which the platform never keeps: the job's output is discarded.
# Only the test stack points it at a file on the node to diagnose a session that fails to start.
c.ExecSpawner.req_output = os.environ.get("HUB_JOB_OUTPUT", "/dev/null")
c.ExecSpawner.req_prologue = ""
c.ExecSpawner.req_epilogue = ""
# A scheduled session may wait for its reservation; the API, not the hub, decides when to give up.
c.ExecSpawner.start_timeout = 24 * 3600
c.ExecSpawner.http_timeout = 300
