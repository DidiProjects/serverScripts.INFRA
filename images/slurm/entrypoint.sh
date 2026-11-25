#!/usr/bin/env bash
# Starts munge, prepares the role and execs the Slurm daemon in the foreground.
#
#   entrypoint.sh slurmctld | slurmdbd | slurmd
#
# The munge key comes from the Compose secret munge_key (/run/secrets), never from the image.
set -euo pipefail

role=${1:?usage: entrypoint.sh slurmctld|slurmdbd|slurmd}

log() { echo "entrypoint[$role]: $*"; }

start_munge() {
  install -d -o munge -g munge -m 0700 /etc/munge /var/lib/munge /var/log/munge
  install -d -o munge -g munge -m 0755 /run/munge
  install -o munge -g munge -m 0400 /run/secrets/munge_key /etc/munge/munge.key
  runuser -u munge -- /usr/sbin/munged
}

# slurm.conf is rendered from the template with the node size of deploy/.env; only the named
# variables are substituted, so a literal $ elsewhere in the file survives.
render_config() {
  local src=/etc/slurm-templates
  : "${NODE_CPUS:?}" "${NODE_MEMORY_MB:?}"
  # shellcheck disable=SC2016  # the names are for envsubst, not for the shell
  envsubst '${NODE_CPUS} ${NODE_MEMORY_MB}' <"$src/slurm.conf.tmpl" >/etc/slurm/slurm.conf
  install -m 0644 "$src/cgroup.conf" /etc/slurm/cgroup.conf
}

# cgroup v2 forbids processes in a cgroup that delegates controllers to children. The container
# starts with everything in its namespace root, so move it to a leaf and hand the controllers
# down; slurmd then creates the job cgroups under the root (cgroup.conf: IgnoreSystemd).
prepare_cgroups() {
  local root=/sys/fs/cgroup
  [ -f "$root/cgroup.controllers" ] || { log "cgroup v2 not mounted"; exit 1; }
  if [ ! -w "$root/cgroup.procs" ]; then
    mount -o remount,rw "$root"
  fi
  mkdir -p "$root/init"
  # Reading cgroup.procs while moving its entries skips some (first CI run: EBUSY on
  # subtree_control), so repeat until the root is empty.
  local pid _
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    # Pseudo-files report size 0, so test the content, not [ -s ].
    [ -n "$(<"$root/cgroup.procs")" ] || break
    for pid in $(<"$root/cgroup.procs"); do
      echo "$pid" >"$root/init/cgroup.procs" 2>/dev/null || true
    done
  done
  [ -z "$(<"$root/cgroup.procs")" ] || { log "processes left in the cgroup root: $(tr '\n' ' ' <"$root/cgroup.procs")"; exit 1; }
  # Only what the job cgroups use; anything else the kernel offers is left alone.
  local controller
  for controller in cpuset cpu memory pids; do
    grep -qw "$controller" "$root/cgroup.controllers" || { log "cgroup controller $controller missing"; exit 1; }
    # A restarted container finds them already enabled; writing again would fail with EBUSY.
    grep -qw "$controller" "$root/cgroup.subtree_control" || echo "+$controller" >"$root/cgroup.subtree_control"
  done
  log "cgroups ready: $(cat "$root/cgroup.subtree_control")"
}

start_munge
case "$role" in
  slurmctld)
    render_config
    # Bind mounts arrive owned by root; slurmctld drops to SlurmUser before writing state.
    chown slurm:slurm /var/spool/slurmctld /var/log/slurm
    log "starting"
    exec slurmctld -D
    ;;
  slurmdbd)
    STORAGE_PASS=$(</run/secrets/mariadb_password)
    export STORAGE_PASS
    # shellcheck disable=SC2016  # the name is for envsubst, not for the shell
    envsubst '${STORAGE_PASS}' </etc/slurm-templates/slurmdbd.conf.tmpl >/etc/slurm/slurmdbd.conf
    unset STORAGE_PASS
    chown slurm:slurm /etc/slurm/slurmdbd.conf /var/log/slurm
    chmod 0600 /etc/slurm/slurmdbd.conf
    log "starting"
    exec slurmdbd -D
    ;;
  slurmd)
    prepare_cgroups
    # Configless: slurm.conf and cgroup.conf come from slurmctld, so the node never needs a copy.
    log "starting"
    exec slurmd -D --conf-server "${SLURMCTLD_HOST:-slurmctld}"
    ;;
  *)
    log "unknown role"
    exit 2
    ;;
esac
