#!/usr/bin/env bash
# Baseline of the accounting database: the cluster and the three classes of the plan (section 5.7).
# Run by the slurm-setup service at every start; every step is idempotent. The scripts-api owns
# everything above this baseline: accounts, people, limits per class (decision 12.15).
set -euo pipefail

# What sacctmgr answers when the baseline is already in place, all success here: "Already exists",
# "Already existing account" (accounts), "Nothing new added", "Nothing added" with "Request didn't
# affect anything" (an existing user), "Nothing modified" (seen on the VM's second start).
sacctmgr_i() {
  local out
  if ! out=$(sacctmgr --immediate --noheader "$@" 2>&1); then
    grep -qiE 'already exist|nothing (new )?added|nothing modified|didn.t affect anything' <<<"$out" || { echo "$out" >&2; return 1; }
  fi
}
add() { sacctmgr_i add "$@"; }

add cluster exec
add qos alta
add qos normal
add qos fundo

# Sessions are never preempted: only fundo (AI batches) is, by alta and normal. A preempted batch
# gets SIGTERM, GraceTime to save its progress, and goes back to the queue (PreemptMode=REQUEUE).
sacctmgr_i modify qos where name=alta set Priority=1000 Preempt=fundo PreemptMode=cluster
sacctmgr_i modify qos where name=normal set Priority=100 Preempt=fundo PreemptMode=cluster
sacctmgr_i modify qos where name=fundo set Priority=0 Preempt='' PreemptMode=requeue GraceTime=120

# The scripts-api's operator identity: creates and removes reservations, ends sessions on the
# admin's behalf. Its account cannot submit anything, so the identity never runs code.
add account ops Description=operators Organization=exec MaxSubmitJobs=0
sacctmgr_i modify account where name=ops set MaxSubmitJobs=0
add user scripts-api DefaultAccount=ops AdminLevel=Operator
sacctmgr_i modify user where name=scripts-api set AdminLevel=Operator

# New accounts inherit from root: every person may use the three classes, normal by default; the
# partitions decide which class goes where.
sacctmgr_i modify account where name=root cluster=exec set QOS=alta,normal,fundo DefaultQOS=normal

echo "accounting: baseline in place"
sacctmgr --noheader --parsable2 show qos format=Name,Priority,Preempt,PreemptMode,GraceTime
