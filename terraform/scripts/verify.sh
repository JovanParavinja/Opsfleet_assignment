#!/usr/bin/env bash
# Check that a deploy is live, not only applied. Terraform returning means the
# API calls succeeded; this checks that Karpenter can actually launch nodes:
#   1. the Karpenter controller Deployment has rolled out
#   2. every EC2NodeClass is Ready: Karpenter resolved its AMI alias, subnets,
#      security groups and instance profile
#   3. every NodePool is Ready (it needs a Ready EC2NodeClass)
# Each check waits up to VERIFY_TIMEOUT. On a failure it prints the status
# conditions of the controller, every EC2NodeClass and every NodePool, and
# exits non-zero without running the later checks.
#
# Uses the current kubectl context (`make kubeconfig`, or KUBECONFIG).
#
# Usage: scripts/verify.sh
# Environment:
#   DRY_RUN=1       print the commands instead of running them
#   VERIFY_TIMEOUT  how long each check may wait (default: 5m)
#   KUBECTL         kubectl binary (default: kubectl)
set -euo pipefail

KUBECTL=${KUBECTL:-kubectl}
DRY_RUN=${DRY_RUN:-0}
VERIFY_TIMEOUT=${VERIFY_TIMEOUT:-5m}
NAMESPACE=kube-system
NODECLASSES=ec2nodeclasses.karpenter.k8s.aws
NODEPOOLS=nodepools.karpenter.sh

log() { printf '==> %s\n' "$*"; }

# Runs a command, or only prints it (prefixed '+ ') when DRY_RUN=1.
run() {
  if [[ $DRY_RUN == 1 ]]; then
    printf '+ %s\n' "$*"
  else
    "$@"
  fi
}

# Every object's status conditions, one line each:
#   EC2NodeClass/default
#     AMIsReady=False  AMINotFound: ...
CONDITIONS='{range .items[*]}{.kind}/{.metadata.name}{"\n"}{range .status.conditions[*]}{"  "}{.type}={.status}{"  "}{.reason}{": "}{.message}{"\n"}{end}{end}'

conditions() { # kubectl arguments (a `get` of a list)
  "$KUBECTL" "$@" -o jsonpath="$CONDITIONS" || true
}

diagnose() {
  log "Karpenter controller"
  conditions -n "$NAMESPACE" get deployments.apps --field-selector metadata.name=karpenter
  "$KUBECTL" -n "$NAMESPACE" get pods -l app.kubernetes.io/name=karpenter -o wide || true
  log "EC2NodeClasses"
  conditions get "$NODECLASSES"
  log "NodePools"
  conditions get "$NODEPOOLS"
  cat <<'EOF'
Common causes (https://karpenter.sh/docs/concepts/nodeclasses/):
  AMIsReady=False              no AMI matches the alias: bottlerocket_version must ship the
                               aws-k8s-<kubernetes_version> variant
  SubnetsReady=False,
  SecurityGroupsReady=False    nothing carries the karpenter.sh/discovery tag the EC2NodeClass selects
  InstanceProfileReady=False   Karpenter could not create the instance profile for the node role
  NodeClassReady=False         (NodePool) its EC2NodeClass is not Ready, see above
EOF
}

fail() {
  printf 'error: %s\n' "$1" >&2
  diagnose >&2
  exit 1
}

[[ $DRY_RUN == 1 ]] || log "kubectl context: $("$KUBECTL" config current-context 2>/dev/null || echo "(from KUBECONFIG)")"

log "Waiting up to $VERIFY_TIMEOUT for the Karpenter controller to roll out"
run "$KUBECTL" -n "$NAMESPACE" rollout status deployment/karpenter --timeout="$VERIFY_TIMEOUT" ||
  fail "the Karpenter controller did not roll out within $VERIFY_TIMEOUT"

log "Waiting up to $VERIFY_TIMEOUT for every EC2NodeClass to be Ready"
run "$KUBECTL" wait --for=condition=Ready "$NODECLASSES" --all --timeout="$VERIFY_TIMEOUT" ||
  fail "an EC2NodeClass is not Ready (or there is none): Karpenter cannot launch nodes"

log "Waiting up to $VERIFY_TIMEOUT for every NodePool to be Ready"
run "$KUBECTL" wait --for=condition=Ready "$NODEPOOLS" --all --timeout="$VERIFY_TIMEOUT" ||
  fail "a NodePool is not Ready (or there is none): Karpenter will not use it"

[[ $DRY_RUN == 1 ]] || log "Verified: the Karpenter controller is running, and every EC2NodeClass and NodePool is Ready"
