#!/usr/bin/env bash
# Prolog of the compute node (root, before each job starts): the folder the session reads its
# notices from, /run/exec-notice/<job>, bound read-only at /run/exec (decision 12.23). Readable by
# the job's group only; written by slurmd's entrypoint as root. Never fails: a failing Prolog
# drains the node, and a session without notices still runs.
#
# For an internet job (partition ide-net) also its egress-proxy token (roadmap 3.5): one copy in
# that folder, for the session's proxy address, one in /run/egress-tokens, the volume the
# egress-proxy checks it against. There it is readable by Squid's helpers only (group proxy, 13,
# of the egress-proxy image).
PATH=/usr/bin:/bin
[[ ${SLURM_JOB_ID:-} =~ ^[0-9]+$ ]] && [[ ${SLURM_JOB_GID:-} =~ ^[0-9]+$ ]] || exit 0
dir=/run/exec-notice/$SLURM_JOB_ID
install -d -m 0755 /run/exec-notice
install -d -m 0750 -o root -g "$SLURM_JOB_GID" "$dir" && install -m 0644 /dev/null "$dir/notice"
if [ "${SLURM_JOB_PARTITION:-}" = ide-net ] && [ -d /run/egress-tokens ]; then
  # printf is a builtin: the token never shows in a process list sessions could read.
  token=$(od -An -tx1 -N24 /dev/urandom | tr -d '[:space:]')
  chown root:13 /run/egress-tokens && chmod 0750 /run/egress-tokens
  (
    umask 0337
    printf '%s\n' "$token" >"/run/egress-tokens/.$SLURM_JOB_ID"
    printf '%s\n' "$token" >"$dir/proxy-token"
  )
  chgrp 13 "/run/egress-tokens/.$SLURM_JOB_ID" && mv -f "/run/egress-tokens/.$SLURM_JOB_ID" "/run/egress-tokens/$SLURM_JOB_ID"
  chgrp "$SLURM_JOB_GID" "$dir/proxy-token"
fi
exit 0
