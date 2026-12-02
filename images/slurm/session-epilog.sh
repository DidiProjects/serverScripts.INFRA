#!/usr/bin/env bash
# Epilog of the compute node (root, after each job): closes the job's encrypted project and
# removes its notice folder and session token (session-prolog.sh), so neither the plaintext nor
# a token outlives the job. Never fails: a failing Epilog drains the node.
PATH=/usr/bin:/bin
[[ ${SLURM_JOB_ID:-} =~ ^[0-9]+$ ]] || exit 0
mnt=/srv/exec/mnt/$SLURM_JOB_ID
if [ -d "$mnt" ]; then
  # umount, not fusermount3: in slurmd's container fusermount3 is refused even as root
  # ("Permission denied", measured in the queue test) where umount works. Lazy as a fallback: a
  # process the job left behind must not keep the plaintext open.
  umount "$mnt" 2>/dev/null || umount -l "$mnt" 2>/dev/null
  rmdir "$mnt" 2>/dev/null
fi
rm -rf "/run/exec-notice/$SLURM_JOB_ID"
rm -f "/run/session-tokens/$SLURM_JOB_ID"
exit 0
