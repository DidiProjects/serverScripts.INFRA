#!/usr/bin/env bash
# Prolog of the compute node (root, before each job starts): the folder the session reads its
# notices from, /run/exec-notice/<job>, bound read-only at /run/exec (decision 12.23). Readable by
# the job's group only; written by slurmd's entrypoint as root. Never fails: a failing Prolog
# drains the node, and a session without notices still runs.
PATH=/usr/bin:/bin
[[ ${SLURM_JOB_ID:-} =~ ^[0-9]+$ ]] && [[ ${SLURM_JOB_GID:-} =~ ^[0-9]+$ ]] || exit 0
dir=/run/exec-notice/$SLURM_JOB_ID
install -d -m 0755 /run/exec-notice
install -d -m 0750 -o root -g "$SLURM_JOB_GID" "$dir" && install -m 0644 /dev/null "$dir/notice"
exit 0
