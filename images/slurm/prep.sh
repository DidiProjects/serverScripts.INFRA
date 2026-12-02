#!/usr/bin/env bash
# Package preparation (roadmap 3.6, plan 5.3): the job script of a preparation, which the
# scripts-api submits as the person (partition prep), before the session opens. Installs the
# session's list into the project's library, ~/.libs (home being the project's .ide folder, as in
# the session), with the session's own IDE image, and no project data: the home is an empty
# folder of this job, with only .libs bound into it. The session firewall applies, so only the
# internal mirrors are reachable.
#
# From the job's environment:
#   PREP_PROJECT  project slug          PREP_SESSION  the session's id (names the status file)
#   PREP_IDE      jupyter|rstudio|vscode|terminal
#   PREP_R, PREP_PYTHON, PREP_NODE      space-separated package lists (exec_prep.py checks names)
# Writes /srv/exec/prep-logs/<project>/<session>.json (status, read by the API); the job's own
# output is the log, which the API points at <session>.log in the same folder.
set -euo pipefail

fail() { echo "prep: $*" >&2; exit 1; }
[[ ${PREP_PROJECT:-} =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || fail "bad PREP_PROJECT"
[[ ${PREP_SESSION:-} =~ ^[A-Za-z0-9-]{1,64}$ ]] || fail "bad PREP_SESSION"
case ${PREP_IDE:-} in jupyter | rstudio | vscode | terminal) ;; *) fail "bad PREP_IDE" ;; esac

project_dir=/srv/exec/projects/$PREP_PROJECT
logs=/srv/exec/prep-logs/$PREP_PROJECT
[ -d "$project_dir" ] || fail "project folder missing: $PREP_PROJECT"
# An encrypted project: the plaintext the node's Prolog opened for this job (roadmap 4.2).
if [ -f "$project_dir/gocryptfs.conf" ]; then
  project_dir=/srv/exec/mnt/$SLURM_JOB_ID
  mountpoint -q "$project_dir" || fail "project not opened for this job"
fi
[ -d "$logs" ] || fail "preparation log folder missing: $PREP_PROJECT"

# What is installed belongs to the project group (setgid folder), closed to everyone else.
umask 0007
mkdir -p "$project_dir/.ide/.libs"
home=$(mktemp -d)
mkdir "$home/.libs"
trap 'rm -rf "$home"' EXIT

for var in PREP_IDE PREP_R PREP_PYTHON PREP_NODE; do
  export "APPTAINERENV_${var}=${!var:-}"
done
# The same home path as the session's, so the venv's absolute paths hold there.
apptainer exec --containall --cleanenv \
  --home "$home:/home/$PREP_PROJECT/.ide" \
  --bind "$project_dir/.ide/.libs:/home/$PREP_PROJECT/.ide/.libs" \
  --bind "$logs:/run/prep" \
  "/srv/exec/images/ide-$PREP_IDE.sif" \
  /usr/bin/python3 /opt/ide/libexec/exec_prep.py "/run/prep/$PREP_SESSION.json"
