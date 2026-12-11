#!/usr/bin/env bash
# Validate the node-pool chart and the developer examples against the real
# Karpenter CRDs (OpenAPI schema and CEL rules) on a throwaway kind cluster.
# Needs docker, kind, kubectl, helm and jq; never needs AWS.
#
# Usage: scripts/validate-manifests.sh [--self-test | --versions]
#   (no flag)    check the example images (scripts/check-images.sh), then the
#                self-test, then the rendered chart and examples/.
#   --self-test  only prove that validation is real: invalid NodePools must be
#                rejected by the API server.
#   --versions   print the versions it validates against, then exit.
#
# Environment:
#   KIND_CLUSTER_NAME     kind cluster to use (default: karpenter-validate). An
#                         existing cluster is reused and never deleted.
#   KEEP_CLUSTER          1 keeps a cluster this script created (default: 0).
#   KARPENTER_VERSION     karpenter-crd chart version (default: karpenter_version
#                         in variables.tf).
#   BOTTLEROCKET_VERSION  release in the chart's AMI alias (default:
#                         bottlerocket_version in variables.tf).
#   KIND_NODE_IMAGE       node image (default: Kubernetes 1.37, pinned by digest;
#                         scripts/tests/run.sh checks it matches kubernetes_version).
#
# Your kubeconfig and current context are never touched: kind, kubectl and
# helm use a temporary kubeconfig that is removed on exit.
set -euo pipefail

usage() { printf 'Usage: %s [--self-test | --versions]  (see the header of this script)\n' "$0"; }

mode=all
case "${1:-}" in
  "") ;;
  --self-test) mode=self-test ;;
  --versions) mode=versions ;;
  -h | --help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

# Absolute directory path. On Git Bash this is the C:/ form, so native Windows
# builds of kind, kubectl and helm resolve it too; elsewhere it is plain pwd.
abs_dir() { (cd "$1" && { pwd -W 2>/dev/null || pwd; }); }

ROOT_DIR=$(abs_dir "$(dirname "$0")/..")
CHART_DIR="$ROOT_DIR/charts/karpenter-nodepools"
EXAMPLES_DIR="$ROOT_DIR/examples"
VARIABLES_TF="$ROOT_DIR/variables.tf"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# The default of a string variable in variables.tf, the one place the pinned
# versions are set: the first `default = "..."` line of its top-level block.
tf_default() { # variable
  local value
  value=$(awk -v name="$1" '
    $0 ~ "^variable[[:space:]]+\"" name "\"[[:space:]]*[{]" { on = 1; next }
    on && /^}/ { exit }
    on && /^[[:space:]]*default[[:space:]]*=[[:space:]]*"/ {
      sub(/^[[:space:]]*default[[:space:]]*=[[:space:]]*"/, ""); sub(/".*/, ""); print; exit
    }' "$VARIABLES_TF")
  [[ -n $value ]] || die "cannot read the default of variable \"$1\" from $VARIABLES_TF"
  printf '%s\n' "$value"
}

KIND_CLUSTER_NAME=${KIND_CLUSTER_NAME:-karpenter-validate}
KEEP_CLUSTER=${KEEP_CLUSTER:-0}
if [[ -z ${KARPENTER_VERSION:-} ]]; then KARPENTER_VERSION=$(tf_default karpenter_version); fi
if [[ -z ${BOTTLEROCKET_VERSION:-} ]]; then BOTTLEROCKET_VERSION=$(tf_default bottlerocket_version); fi
KIND_NODE_IMAGE=${KIND_NODE_IMAGE:-kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}

if [[ $mode == versions ]]; then
  printf '%s\n' "KARPENTER_VERSION=$KARPENTER_VERSION" "BOTTLEROCKET_VERSION=$BOTTLEROCKET_VERSION" \
    "KIND_NODE_IMAGE=$KIND_NODE_IMAGE"
  exit 0
fi

for tool in docker kind kubectl helm jq; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required but not installed"
done

WORK_DIR=$(abs_dir "$(mktemp -d "${TMPDIR:-/tmp}/validate-manifests.XXXXXX")")
export KUBECONFIG="$WORK_DIR/kubeconfig"
created_cluster=0

cleanup() {
  local status=$?
  if [[ $created_cluster == 1 ]]; then
    if [[ $KEEP_CLUSTER == 1 ]]; then
      log "Keeping kind cluster '$KIND_CLUSTER_NAME' (kubeconfig: kind get kubeconfig --name $KIND_CLUSTER_NAME)"
    else
      log "Deleting kind cluster '$KIND_CLUSTER_NAME'"
      kind delete cluster --name "$KIND_CLUSTER_NAME" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 ||
        printf 'warning: could not delete kind cluster %s\n' "$KIND_CLUSTER_NAME" >&2
    fi
  fi
  rm -rf "$WORK_DIR"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Server-side dry run with strict field validation. Warnings (for example Pod
# Security "restricted" violations) count as failures.
dry_run() {
  local output
  if ! output=$(kubectl apply --dry-run=server --validate=strict "$@" 2>&1); then
    printf '%s\n' "$output" >&2
    return 1
  fi
  printf '%s\n' "$output"
  if grep -q '^Warning:' <<<"$output"; then
    printf 'error: the API server returned warnings\n' >&2
    return 1
  fi
}

# Minimal NodePool with a single requirement ($1, a YAML flow mapping).
probe_nodepool() {
  cat <<EOF
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: self-test
spec:
  template:
    spec:
      nodeClassRef: {group: karpenter.k8s.aws, kind: EC2NodeClass, name: default}
      requirements:
        - $1
EOF
}

# The manifest must be rejected, and for the expected reason: an unreachable
# API server or a missing CRD must not pass as "rejected".
expect_rejected() {
  local description=$1 expected_error=$2 manifest=$3 output
  if output=$(kubectl apply --dry-run=server -f - <<<"$manifest" 2>&1); then
    die "self-test: $description was accepted; validation is not enforced"
  fi
  if ! grep -qF -- "$expected_error" <<<"$output"; then
    printf '%s\n' "$output" >&2
    die "self-test: $description was rejected for an unexpected reason"
  fi
  printf '    rejected: %s\n' "$description"
}

self_test() {
  log "Self-test: invalid NodePools must be rejected"
  expect_rejected "unknown requirement operator (OpenAPI schema)" \
    'Unsupported value: "Bogus"' \
    "$(probe_nodepool '{key: kubernetes.io/arch, operator: Bogus, values: [amd64]}')"
  expect_rejected "'In' requirement without values (CEL rule)" \
    "requirements with operator 'In' must have a value defined" \
    "$(probe_nodepool '{key: kubernetes.io/arch, operator: In, values: []}')"
  echo "self-test: invalid NodePool rejected as expected"
}

# Fail fast, before spending time on a cluster.
rendered="$WORK_DIR/karpenter-nodepools.yaml"
if [[ $mode == all ]]; then
  [[ -d $EXAMPLES_DIR ]] || die "examples directory not found: $EXAMPLES_DIR"
  log "Rendering charts/karpenter-nodepools"
  # Shaped like the values Terraform renders (local.nodepool_values).
  cat >"$WORK_DIR/values.yaml" <<EOF
clusterName: validate
nodeRoleName: validate-karpenter-node
amiAlias: bottlerocket@$BOTTLEROCKET_VERSION
tags:
  Project: validate
  ManagedBy: terraform
EOF
  helm template karpenter-nodepools "$CHART_DIR" --namespace kube-system \
    --values "$WORK_DIR/values.yaml" >"$rendered"

  log "Checking the example images: pinned by digest, linux/amd64 and linux/arm64"
  bash "$ROOT_DIR/scripts/check-images.sh" "$EXAMPLES_DIR"/*.yaml
fi

existing_clusters=$(kind get clusters 2>/dev/null) || die "kind cannot list clusters; is Docker running?"
if grep -qx -- "$KIND_CLUSTER_NAME" <<<"$existing_clusters"; then
  log "Reusing existing kind cluster '$KIND_CLUSTER_NAME' (it will be left running)"
  kind get kubeconfig --name "$KIND_CLUSTER_NAME" >"$KUBECONFIG"
else
  log "Creating kind cluster '$KIND_CLUSTER_NAME' (about a minute)"
  created_cluster=1 # set first, so an interrupted create is cleaned up too
  kind create cluster --name "$KIND_CLUSTER_NAME" --image "$KIND_NODE_IMAGE" \
    --kubeconfig "$KUBECONFIG" --wait 2m --quiet
fi

log "Installing karpenter-crd $KARPENTER_VERSION"
helm upgrade --install karpenter-crd oci://public.ecr.aws/karpenter/karpenter-crd \
  --version "$KARPENTER_VERSION" --namespace kube-system >/dev/null
kubectl wait --for=condition=Established --timeout=60s \
  crd/nodepools.karpenter.sh crd/ec2nodeclasses.karpenter.k8s.aws

self_test
if [[ $mode == self-test ]]; then exit 0; fi

log "Validating the rendered node-pool chart"
dry_run -f "$rendered"

log "Validating examples/"
# Namespaced objects can only be dry-run in an existing namespace, so the
# namespace file is applied for real.
kubectl apply -f "$EXAMPLES_DIR/namespace.yaml"
dry_run -f "$EXAMPLES_DIR"

echo "PASS: node-pool chart and examples validated against Karpenter $KARPENTER_VERSION CRDs"
