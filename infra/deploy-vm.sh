#!/usr/bin/env bash
# The physical server's half of a deploy: the CI of serverScripts.API and of this repository
# reaches the server by SSH over Tailscale after a merge to main, and runs (docs/OPERACAO.md,
# section 3):
#
#   ~/projects/serverScripts.INFRA/infra/deploy-vm.sh api <sha>
#   ~/projects/serverScripts.INFRA/infra/deploy-vm.sh infra <sha>
#
# For infra, the VM first gets infra/ and deploy/ exactly as they are at <sha>, which must be on
# main (the VM has no access to GitHub). Files that only the VM has (deploy/.env, secrets) are not
# in the repository and are never touched. Then infra/deploy.sh runs inside the VM, as root.
set -euo pipefail

CLONE=${CLONE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
VM_USER=${VM_USER:-ops}
VM_DOMAIN=${VM_DOMAIN:-exec}
VM_DIR=${VM_DIR:-exec-infra}

die() { echo "deploy-vm: $*" >&2; exit 1; }
step() { echo "deploy-vm: $*"; }

component=${1:-}
sha=${2:-}
case "$component" in api | infra) ;; *) die "usage: deploy-vm.sh api|infra <40-character commit sha>" ;; esac
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "usage: deploy-vm.sh api|infra <40-character commit sha>"

# The VM's address on libvirt's network, from its DHCP lease (no address kept in the repository).
vm_ip=${VM_IP:-$(virsh -c qemu:///system domifaddr "$VM_DOMAIN" --source lease 2>/dev/null |
  awk '$3 == "ipv4" { sub("/.*", "", $4); print $4; exit }')}
[ -n "$vm_ip" ] || die "no address for the VM '$VM_DOMAIN' (is it running? virsh start $VM_DOMAIN)"
vm=(ssh -o BatchMode=yes -o ConnectTimeout=15 "$VM_USER@$vm_ip")

if [ "$component" = infra ]; then
  git -C "$CLONE" fetch -q origin main
  git -C "$CLONE" merge-base --is-ancestor "$sha" origin/main || die "$sha is not on main"
  # The server's clone follows main, so its next run is this script's newest version.
  if [ "$(git -C "$CLONE" branch --show-current)" = main ]; then
    git -C "$CLONE" merge -q --ff-only origin/main || step "the server's clone could not fast-forward; continuing"
  fi
  step "copying infra/ and deploy/ at ${sha:0:7} into the VM"
  git -C "$CLONE" archive "$sha" infra deploy | "${vm[@]}" "mkdir -p ~/$VM_DIR && tar -x -C ~/$VM_DIR"
fi

ides=()
if [ "$component" = infra ]; then
  # Each IDE against the version its own .sif came from, which IDE_IMAGES records only once the
  # conversion finished: a stack version is no proof (a deploy cut off mid-conversion, 2026-12-03,
  # left the stack on one version and the terminal never converted). An IDE converts when it has
  # no entry, an unknown or unrelated tag, or its files (or the shared ones) changed since.
  converted=$("${vm[@]}" "sudo sed -n 's/^IDE_IMAGES=//p' ~/$VM_DIR/deploy/.env" | tail -n 1)
  for ide in jupyter rstudio vscode terminal; do
    previous=$(sed -nE "s/.*\"$ide\": *\"[^\"]*:([0-9a-f]{40})\".*/\1/p" <<<"$converted")
    if [ -z "$previous" ] || ! git -C "$CLONE" merge-base --is-ancestor "$previous" "$sha" 2>/dev/null ||
      [ -n "$(git -C "$CLONE" diff --name-only "$previous" "$sha" -- "images/ide-$ide" images/ide-common images/shared)" ]; then
      ides+=("$ide")
    fi
  done
  [ ${#ides[@]} -gt 0 ] || ides=(-)
  step "IDE images to convert: $([ "${ides[*]}" = - ] && echo none || echo "${ides[*]}")"
fi

step "running the deploy inside the VM"
"${vm[@]}" "sudo ~/$VM_DIR/infra/deploy.sh $component $sha ${ides[*]}"
