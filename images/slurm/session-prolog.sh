#!/usr/bin/env bash
# Prolog of the compute node (root, before each job starts): the folder the session reads its
# notices from, /run/exec-notice/<job>, bound read-only at /run/exec (decision 12.23). Readable by
# the job's group only; written by slurmd's entrypoint as root. Never fails: a failing Prolog
# drains the node, and a session without notices still runs.
#
# For a session (partitions ide and ide-net) also its token, with which it names its job to the
# egress layer (roadmaps 3.3, 3.5): the egress-proxy and the git-gateway. One copy in that
# folder (files "token" and "job"), for the session; one in /run/session-tokens/<job>, the volume
# those services check it against, with the job's project and person, readable by group 13 only
# (proxy in the egress-proxy image; the git-gateway joins it). The Epilog removes both.
PATH=/usr/bin:/bin
[[ ${SLURM_JOB_ID:-} =~ ^[0-9]+$ ]] && [[ ${SLURM_JOB_GID:-} =~ ^[0-9]+$ ]] || exit 0
dir=/run/exec-notice/$SLURM_JOB_ID
install -d -m 0755 /run/exec-notice
install -d -m 0750 -o root -g "$SLURM_JOB_GID" "$dir" && install -m 0644 /dev/null "$dir/notice"
case ${SLURM_JOB_PARTITION:-} in ide | ide-net) ;; *) exit 0 ;; esac
tokens=/run/session-tokens
[ -d "$tokens" ] || exit 0
# The project is the job's account, proj-<slug> (the scripts-api's ensure_account).
project=${SLURM_JOB_ACCOUNT#proj-}
[[ ${SLURM_JOB_ACCOUNT:-} == proj-* ]] && [[ $project =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || exit 0
# printf is a builtin: the token never shows in a process list sessions could read.
token=$(od -An -tx1 -N24 /dev/urandom | tr -d '[:space:]')
chown root:13 "$tokens" && chmod 0750 "$tokens"
(
  umask 0337
  printf '%s\n%s\n%s\n' "$token" "$project" "${SLURM_JOB_USER:-}" >"$tokens/.$SLURM_JOB_ID"
  printf '%s\n' "$token" >"$dir/token"
  printf '%s\n' "$SLURM_JOB_ID" >"$dir/job"
)
chgrp 13 "$tokens/.$SLURM_JOB_ID" && mv -f "$tokens/.$SLURM_JOB_ID" "$tokens/$SLURM_JOB_ID"
chgrp "$SLURM_JOB_GID" "$dir/token" "$dir/job"
exit 0
