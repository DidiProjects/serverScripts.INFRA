#!/usr/bin/env bash
# Checks that the image carries every piece the platform relies on: the four daemons, the
# plugins chosen in deploy/config/slurm (JWT auth, cgroup v2, MariaDB accounting, cons_tres,
# QoS preemption), the slurmrestd API version the scripts-api client speaks, and Apptainer.
#
#   images/slurm/smoke.sh <image>
set -euo pipefail

image=${1:?usage: smoke.sh <image>}

docker run --rm --entrypoint bash "$image" -euo pipefail -c '
for bin in slurmctld slurmd slurmdbd slurmrestd sbatch scontrol sacctmgr sstat munged apptainer nft; do
  command -v "$bin" >/dev/null || { echo "missing binary: $bin"; exit 1; }
done
for plugin in auth_jwt auth_munge rest_auth_jwt cgroup_v2 proctrack_cgroup task_cgroup jobacct_gather_cgroup \
              accounting_storage_mysql accounting_storage_slurmdbd select_cons_tres preempt_qos \
              openapi_slurmctld openapi_slurmdbd data_parser_v0_0_45; do
  [ -f "/usr/lib/slurm/$plugin.so" ] || { echo "missing plugin: $plugin"; exit 1; }
done
# A plugin whose library is missing at runtime would only fail when a daemon loads it.
# ldd exits non-zero on any static file, so its status is ignored and only its output read
# (under pipefail, a piped ldd hid a missing libnuma from slurmd).
missing=0
for f in /usr/sbin/slurm* /usr/bin/s* /usr/lib/slurm/*.so; do
  libs=$(ldd "$f" 2>/dev/null | grep "not found" || true)
  if [ -n "$libs" ]; then echo "$f: $libs"; missing=1; fi
done
[ "$missing" = 0 ] || exit 1
slurmctld -V
apptainer --version
id slurm
'
echo "smoke: $image ok"
