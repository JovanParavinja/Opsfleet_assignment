#!/usr/bin/env bash
# Deploy the example workloads (examples/) and show where Karpenter placed them:
# an x86 Deployment, a Graviton Deployment and a multi-arch one that prefers
# Graviton. Each demo pod logs one line with its CPU architecture and node; the
# node listing adds each node's capacity type (spot or on-demand).
#
# Uses the current kubectl context (`make kubeconfig` points it at the cluster).
#
# Usage: scripts/demo.sh
# Environment:
#   DRY_RUN=1        print the commands instead of running them
#   ROLLOUT_TIMEOUT  how long to wait for nodes and pods (default: 10m)
#   KUBECTL          kubectl binary (default: kubectl)
set -euo pipefail

KUBECTL=${KUBECTL:-kubectl}
DRY_RUN=${DRY_RUN:-0}
ROLLOUT_TIMEOUT=${ROLLOUT_TIMEOUT:-10m}
NAMESPACE=demo
SELECTOR=app.kubernetes.io/part-of=demo

log() { printf '==> %s\n' "$*"; }

# Runs a command, or only prints it (prefixed '+ ') when DRY_RUN=1.
run() {
  if [[ $DRY_RUN == 1 ]]; then
    printf '+ %s\n' "$*"
  else
    "$@"
  fi
}

cd "$(dirname "$0")/.."

[[ $DRY_RUN == 1 ]] || log "kubectl context: $("$KUBECTL" config current-context)"

log "Deploying the examples"
# The namespace goes first: `apply -f examples/` reads files alphabetically.
run "$KUBECTL" apply -f examples/namespace.yaml
run "$KUBECTL" apply -f examples/

log "Waiting up to $ROLLOUT_TIMEOUT for Karpenter to launch nodes and the pods to become ready"
run "$KUBECTL" -n "$NAMESPACE" wait deployment --all --for=condition=Available --timeout="$ROLLOUT_TIMEOUT"

log "Nodes (architecture, capacity type, instance type)"
run "$KUBECTL" get nodes -L kubernetes.io/arch,karpenter.sh/capacity-type,node.kubernetes.io/instance-type

log "Demo pods (first log line of each)"
if [[ $DRY_RUN == 1 ]]; then
  run "$KUBECTL" -n "$NAMESPACE" get pods -l "$SELECTOR" -o name
  run "$KUBECTL" -n "$NAMESPACE" logs "<pod>"
  exit 0
fi
for pod in $("$KUBECTL" -n "$NAMESPACE" get pods -l "$SELECTOR" -o name); do
  line=$("$KUBECTL" -n "$NAMESPACE" logs "$pod")
  printf '  %-40s %s\n' "${pod#pod/}" "${line%%$'\n'*}"
done
