#!/bin/bash
# The CPU time a session job has used so far, for the scripts-api's inactivity check (API roadmap
# 5.2): run as root by slurmd's session loop every 30 s.
#
#   session-activity.sh <job id> <the job's cgroup directory> <output directory>
#
# Writes <output>/<job id>.json = {"cpu_seconds": <cpu.stat usage_usec / 1e6>, "at": <epoch>}
# through a temporary file, so the API never reads half of it. The folder is root's and read-only
# in the API, and the session cannot reach it: nobody fakes activity. No cpu.stat (the job ended
# in between): nothing is written, and the API counts nothing.
set -euo pipefail

job=$1 cgroup=$2 out=$3
[[ $job =~ ^[0-9]+$ ]] || { echo "session-activity: bad job id" >&2; exit 2; }
usec=$(awk '$1 == "usage_usec" { print $2; exit }' "$cgroup/cpu.stat" 2>/dev/null || true)
[[ $usec =~ ^[0-9]+$ ]] || exit 0
printf '{"cpu_seconds": %d.%06d, "at": %d}\n' $((usec / 1000000)) $((usec % 1000000)) "$(date +%s)" \
  >"$out/.$job.json.tmp"
mv -f "$out/.$job.json.tmp" "$out/$job.json"
