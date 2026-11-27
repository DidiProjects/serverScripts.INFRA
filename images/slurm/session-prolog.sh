#!/usr/bin/env bash
# Prolog of the compute node (root, before each job starts). Never fails: a failing Prolog drains
# the node; whatever it could not prepare, the job finds missing and stops on its own.
#
# 1. The folder the session reads its notices from, /run/exec-notice/<job>, bound read-only at
#    /run/exec (decision 12.23). Readable by the job's group only; written by slurmd's entrypoint
#    as root.
# 2. For a job of an encrypted project (sessions and preparations), the project opened with
#    gocryptfs at /srv/exec/mnt/<job> (roadmap 4.2): the key comes from the scripts-api for this
#    job (project-key.py) through a pipe, never a file. -sharedstorage: the storage-gateway may
#    open the same project at the same time. The Epilog closes it.
# 3. For a session (partitions ide and ide-net) its token, with which it names its job to the
#    egress layer (roadmaps 3.3, 3.5): the egress-proxy and the git-gateway. One copy in the
#    notice folder (files "token" and "job"), for the session; one in /run/session-tokens/<job>,
#    the volume those services check it against, with the job's project and person, readable by
#    group 13 only (proxy in the egress-proxy image; the git-gateway joins it).
PATH=/usr/bin:/bin
[[ ${SLURM_JOB_ID:-} =~ ^[0-9]+$ ]] && [[ ${SLURM_JOB_GID:-} =~ ^[0-9]+$ ]] || exit 0
dir=/run/exec-notice/$SLURM_JOB_ID
install -d -m 0755 /run/exec-notice
install -d -m 0750 -o root -g "$SLURM_JOB_GID" "$dir" && install -m 0644 /dev/null "$dir/notice"
case ${SLURM_JOB_PARTITION:-} in ide | ide-net | prep) ;; *) exit 0 ;; esac
# The project is the job's account, proj-<slug> (the scripts-api's ensure_account).
project=${SLURM_JOB_ACCOUNT#proj-}
[[ ${SLURM_JOB_ACCOUNT:-} == proj-* ]] && [[ $project =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || exit 0

ciphertext=/srv/exec/projects/$project
if [ -f "$ciphertext/gocryptfs.conf" ]; then
  mnt=/srv/exec/mnt/$SLURM_JOB_ID
  install -d -m 0711 /srv/exec/mnt && install -d -m 0711 "$mnt"
  if ! /usr/local/libexec/exec/project-key.py "$project" "$SLURM_JOB_ID" \
    | gocryptfs -q -nosyslog -allow_other -sharedstorage -passfile /dev/stdin "$ciphertext" "$mnt" \
      >/dev/null 2>&1; then
    echo "prolog: project of job $SLURM_JOB_ID not opened" >&2
    rmdir "$mnt" 2>/dev/null
  fi
fi

case ${SLURM_JOB_PARTITION} in ide | ide-net) ;; *) exit 0 ;; esac
tokens=/run/session-tokens
[ -d "$tokens" ] || exit 0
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
