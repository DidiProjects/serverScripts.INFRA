#!/usr/bin/env bash
# Epilog of the compute node (root, after each job): removes the job's notice folder
# (session-prolog.sh). Never fails: a failing Epilog drains the node.
PATH=/usr/bin:/bin
[[ ${SLURM_JOB_ID:-} =~ ^[0-9]+$ ]] || exit 0
rm -rf "/run/exec-notice/$SLURM_JOB_ID"
exit 0
