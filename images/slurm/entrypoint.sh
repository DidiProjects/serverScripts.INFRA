#!/usr/bin/env bash
# Starts munge, prepares the role and execs the Slurm daemon in the foreground.
#
#   entrypoint.sh slurmctld | slurmdbd | slurmd | slurmrestd | setup | client <command...>
#
# Keys come from Compose secrets (/run/secrets), never from the image: munge_key for the daemons,
# jwt_key where JWTs are verified (slurmctld, slurmdbd), internal_hmac_key where job events are
# signed (slurmctld). slurmrestd gets none.
set -euo pipefail

role=${1:?usage: entrypoint.sh slurmctld|slurmdbd|slurmd|slurmrestd|setup|client <command...>}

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
  # Each core carries a fixed share of memory (plan decision 12.22).
  MEM_PER_CPU=$(( NODE_MEMORY_MB / NODE_CPUS ))
  export MEM_PER_CPU
  # shellcheck disable=SC2016  # the names are for envsubst, not for the shell
  envsubst '${NODE_CPUS} ${NODE_MEMORY_MB} ${MEM_PER_CPU}' <"$src/slurm.conf.tmpl" >/etc/slurm/slurm.conf
  # GPUs on the node (GRES gpu): none until a card is passed through to the VM. Added here, not
  # in the template, so a template deployed ahead of this image still renders; slurmd gets
  # gres.conf from here too (configless).
  local gpus=${NODE_GPUS:-0}
  [[ $gpus =~ ^[0-8]$ ]] || { log "NODE_GPUS must be 0 to 8"; exit 1; }
  rm -f /etc/slurm/gres.conf
  if [ "$gpus" -gt 0 ]; then
    sed -i "s/^NodeName=exec-node /&Gres=gpu:$gpus /" /etc/slurm/slurm.conf
    printf 'NodeName=exec-node Name=gpu File=/dev/nvidia[0-%d]\n' $(( gpus - 1 )) >/etc/slurm/gres.conf
  fi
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

# The cgroup of a job on this node, relative to /sys/fs/cgroup, read from one of its processes:
# the job's own cgroup when the path has one (job_<id>), else that process's. Looking for a
# directory named job_<id> found nothing in CI (2026-11-26); the process's own cgroup file is the
# source of truth.
job_cgroup() {
  local pid path
  pid=$(scontrol listpids "$1" 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { print $1; exit }')
  [ -n "$pid" ] && path=$(cut -d: -f3- "/proc/$pid/cgroup" 2>/dev/null) && [ -n "$path" ] || return 1
  case "$path" in
    */job_"$1"/*) path=${path%%/job_"$1"/*}/job_$1 ;;
  esac
  echo "${path#/}"
}

# Every 30 s, as root, for each job on the node (folders from the node's Prolog, gone with its
# Epilog): its notice from Slurm's view of it (session-notice.sh), its CPU time for the API's
# inactivity check (session-activity.sh; files of jobs gone are removed), and, for jobs in
# partition ide-net, the firewall rule that lets their cgroup reach the egress-proxy, and the
# addresses of the scripts-api and the scripts-worker for the service ports (service_callers). The
# rules are rebuilt in one nft transaction; a job that ended in between makes it fail, and the next
# round retries.
session_loop() {
  local dir job cgroup rules error depth level file caller
  while sleep 30; do
    rules="flush chain inet exec_sessions internet"
    # Who may open the service sessions' ports (plan 5.10), by their current addresses: the
    # scripts-api, which relays to them, and the scripts-worker, which checks their health (the
    # first session never became ready without it, 2026-12-06). Not resolved, nobody gets in.
    rules+=$'\n'"flush set inet exec_sessions service_callers"
    for caller in $(getent ahostsv4 scripts-api scripts-worker 2>/dev/null | awk '{ print $1 }' | sort -u); do
      rules+=$'\n'"add element inet exec_sessions service_callers { $caller }"
    done
    for dir in /run/exec-notice/*/; do
      [ -d "$dir" ] || continue
      job=$(basename "$dir")
      /usr/local/libexec/exec/session-notice.sh "$job" "${dir}notice" || true
      cgroup=$(job_cgroup "$job") || continue
      /usr/local/libexec/exec/session-activity.sh "$job" "/sys/fs/cgroup/$cgroup" /srv/exec/activity || true
      scontrol show job "$job" -o 2>/dev/null | grep -q " Partition=ide-net " || continue
      # nft's level counts from the host's cgroup root, which this container (its own cgroup
      # namespace) cannot see: its depth there is unknown. The job's cgroup id exists at one
      # level only, so one rule per candidate level matches exactly once.
      depth=$(( $(tr -cd / <<<"$cgroup" | wc -c) + 1 ))
      for level in $(seq "$depth" $(( depth + 8 ))); do
        rules+=$'\n'"add rule inet exec_sessions internet socket cgroupv2 level $level \"$cgroup\" tcp dport 3128 accept"
      done
    done
    error=$(nft -f - <<<"$rules" 2>&1) || log "internet rules not applied this round: $error"
    for file in /srv/exec/activity/*.json; do
      [ -e "$file" ] || continue
      job=$(basename "$file" .json)
      [ -d "/run/exec-notice/$job" ] || rm -f "$file"
    done
  done
}

# HS256 key that verifies the tokens the scripts-api signs for each person (AuthAltTypes).
install_jwt_key() {
  install -o slurm -g slurm -m 0600 /run/secrets/jwt_key /etc/slurm/jwt_hs256.key
}

# Where job-event.sh (PrologSlurmctld / EpilogSlurmctld, run as SlurmUser) posts, and the key it
# signs with. Slurm hands those scripts a fixed environment, so both go to files.
install_job_events() {
  printf '%s\n' "${SCRIPTS_API_EVENTS_URL:-}" >/etc/slurm/job-events.url
  install -o slurm -g slurm -m 0400 /run/secrets/internal_hmac_key /etc/slurm/internal_hmac.key
}

# slurmrestd authenticates every request with the caller's JWT (SLURM_JWT=daemon) and must not
# hold the munge key, which would let it act as anyone.
if [ "$role" != slurmrestd ]; then
  start_munge
fi
case "$role" in
  slurmctld)
    render_config
    install_jwt_key
    install_job_events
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
    install_jwt_key
    log "starting"
    exec slurmdbd -D
    ;;
  slurmd)
    prepare_cgroups
    # Where the Prolog asks for an encrypted project's key, and what it signs with
    # (project-key.py); root only. Without either, encrypted projects stay closed.
    install -d -m 0755 /etc/slurm
    printf '%s\n' "${SCRIPTS_API_URL:-}" >/etc/slurm/scripts-api.url
    if [ -f /run/secrets/internal_hmac_key ]; then
      install -o root -g root -m 0400 /run/secrets/internal_hmac_key /etc/slurm/internal_hmac.key
    fi
    # Sessions share this network namespace: without the rules, no node (fail closed).
    nft -f /usr/local/libexec/exec/session-firewall.nft || { log "session firewall not loaded"; exit 1; }
    log "session firewall loaded"
    session_loop &
    # Configless: slurm.conf and cgroup.conf come from slurmctld, so the node never needs a copy.
    log "starting"
    exec slurmd -D --conf-server "${SLURMCTLD_HOST:-slurmctld}"
    ;;
  slurmrestd)
    render_config
    log "starting"
    # Refuses to run as root or SlurmUser; its own unprivileged user, JWT only. Its own hardening
    # calls unshare() for the System V IPC namespace and the file table, which Docker's default
    # seccomp profile denies without SYS_ADMIN (CI, 2026-11-25: "Operation not permitted").
    # The container already gives both: a private IPC namespace, and a process started fresh by
    # this script with no descriptors inherited from anything else. The user check stays on.
    SLURMRESTD_SECURITY=disable_unshare_sysv,disable_unshare_files SLURM_JWT=daemon exec setpriv --reuid=slurmrestd --regid=slurmrestd --init-groups       slurmrestd -a rest_auth/jwt 0.0.0.0:6820
    ;;
  client)
    # A Slurm client (the hub submitting sessions): munge and slurm.conf, then the command.
    shift
    render_config
    log "starting: $*"
    exec "$@"
    ;;
  setup)
    # One-shot: waits for slurmdbd, applies the accounting baseline, exits.
    render_config
    for _ in $(seq 1 60); do
      sacctmgr --noheader show cluster >/dev/null 2>&1 && break
      sleep 2
    done
    exec bash /etc/slurm-templates/accounting.sh
    ;;
  *)
    log "unknown role"
    exit 2
    ;;
esac
