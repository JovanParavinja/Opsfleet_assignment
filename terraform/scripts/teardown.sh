#!/usr/bin/env bash
# Tear down the root stack without leaving EC2 instances behind.
#
# Nodes launched by Karpenter are not in Terraform state. Destroying the stack
# while they run would orphan them (and block VPC deletion through their ENIs),
# so the order is fixed:
#   1. delete the demo workloads (examples/)
#   2. delete all NodePools: Karpenter drains and terminates its nodes
#      (kubectl waits up to NODECLAIM_TIMEOUT for the NodePools to go)
#   3. wait until no NodeClaim is left (Karpenter removes a NodeClaim only after
#      its instance is terminated); fail after another NODECLAIM_TIMEOUT, so the
#      worst case is about 2 x NODECLAIM_TIMEOUT before it gives up
#   4. terraform destroy (asks for confirmation; for unattended runs export
#      TF_CLI_ARGS_destroy=-auto-approve)
#
# Safe to re-run after a partial destroy: if the cluster in Terraform state no
# longer exists in EKS, steps 1-3 are skipped and it goes straight to step 4.
#
# kubectl uses a temporary kubeconfig for the cluster in Terraform state, never
# your current context, so this cannot touch another cluster.
#
# Usage: scripts/teardown.sh
# Environment:
#   DRY_RUN=1          print the commands instead of running them (only the
#                      Terraform outputs are read)
#   NODECLAIM_TIMEOUT  seconds to wait for NodeClaims to go (default: 900)
#   POLL_INTERVAL      seconds between NodeClaim checks (default: 10)
#   TERRAFORM, KUBECTL, AWS  tool binaries (default: terraform, kubectl, aws)
set -euo pipefail

TERRAFORM=${TERRAFORM:-terraform}
KUBECTL=${KUBECTL:-kubectl}
AWS=${AWS:-aws}
DRY_RUN=${DRY_RUN:-0}
NODECLAIM_TIMEOUT=${NODECLAIM_TIMEOUT:-900}
POLL_INTERVAL=${POLL_INTERVAL:-10}

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Runs a command, or only prints it (prefixed '+ ') when DRY_RUN=1.
run() {
  if [[ $DRY_RUN == 1 ]]; then
    printf '+ %s\n' "$*"
  else
    "$@"
  fi
}

# True if EKS still has the cluster. Only "not found" counts as gone: any other
# error (credentials, permissions, throttling) stops the script, because
# destroying while Karpenter nodes might still run would orphan them.
cluster_exists() {
  local err
  if [[ $DRY_RUN == 1 ]]; then
    run "$AWS" eks describe-cluster --name "$cluster" --region "$region" --query cluster.status --output text
    return 0
  fi
  if err=$("$AWS" eks describe-cluster --name "$cluster" --region "$region" --query cluster.status --output text 2>&1 >/dev/null); then
    return 0
  fi
  [[ $err == *ResourceNotFoundException* ]] && return 1
  die "Could not check whether cluster $cluster exists, so nothing was destroyed: $err"
}

karpenter_installed() {
  [[ $DRY_RUN == 1 ]] && return 0
  [[ -n $("$KUBECTL" get crd nodepools.karpenter.sh --ignore-not-found -o name) ]]
}

wait_for_nodeclaims() {
  local deadline=$((SECONDS + NODECLAIM_TIMEOUT)) claims
  log "Waiting up to ${NODECLAIM_TIMEOUT}s for Karpenter to terminate its nodes"
  if [[ $DRY_RUN == 1 ]]; then
    run "$KUBECTL" get nodeclaims.karpenter.sh -o name
    return 0
  fi
  while :; do
    claims=$("$KUBECTL" get nodeclaims.karpenter.sh -o name)
    [[ -z $claims ]] && return 0
    if ((SECONDS >= deadline)); then
      printf '%s\n' "$claims" >&2
      die "Timed out after ${NODECLAIM_TIMEOUT}s: the NodeClaims above still exist, so terraform destroy was NOT run (it would orphan their EC2 instances). Check the Karpenter controller logs (kubectl -n kube-system logs deploy/karpenter), then re-run this script."
    fi
    log "$(grep -c . <<<"$claims") NodeClaim(s) left, checking again in ${POLL_INTERVAL}s"
    sleep "$POLL_INTERVAL"
  done
}

cd "$(dirname "$0")/.."

if ! cluster=$("$TERRAFORM" output -raw cluster_name 2>/dev/null) || [[ -z $cluster ]]; then
  log "No cluster in Terraform state: skipping Kubernetes cleanup"
  run "$TERRAFORM" destroy
  exit 0
fi
region=$("$TERRAFORM" output -raw region)

if ! cluster_exists; then
  log "Cluster $cluster no longer exists in $region (a partial destroy?): skipping the kubeconfig, NodePool and NodeClaim steps"
  log "Destroying the rest of the stack"
  run "$TERRAFORM" destroy
  exit 0
fi

log "Tearing down cluster $cluster in $region"
kubeconfig=$(mktemp "${TMPDIR:-/tmp}/teardown-kubeconfig.XXXXXX")
trap 'rm -f "$kubeconfig"' EXIT
run "$AWS" eks update-kubeconfig --region "$region" --name "$cluster" --kubeconfig "$kubeconfig"
export KUBECONFIG=$kubeconfig

log "Deleting the demo workloads"
run "$KUBECTL" delete -f examples/ --ignore-not-found --wait

if karpenter_installed; then
  log "Deleting all NodePools so that Karpenter drains and terminates its nodes"
  run "$KUBECTL" delete nodepools.karpenter.sh --all --wait --timeout="${NODECLAIM_TIMEOUT}s"
  wait_for_nodeclaims
else
  log "Karpenter CRDs are not installed: no Karpenter nodes to remove"
fi

log "Destroying the stack"
run "$TERRAFORM" destroy
