#!/usr/bin/env bash
# Tests for the Makefile, the operational scripts and the CI/CD workflows.
#
# Nothing here touches AWS, a cluster or a registry. The scripts run against
# stub `terraform`, `kubectl`, `aws` (and `docker`, `kind`, `helm`) executables
# that log their arguments, and/or with DRY_RUN=1. Makefile tests only use
# `make -n` (print, never execute). Needs bash, jq and GNU make.
#
# Usage: scripts/tests/run.sh [test-name ...]   (default: all tests)

# Stub bodies are shell code for the stubs, so they are single-quoted on purpose.
# shellcheck disable=SC2016
set -euo pipefail

TF_DIR=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPTS="$TF_DIR/scripts"

# The workflows sit in terraform/.github/workflows/ until they are activated by
# moving that folder to the repository root (docs/ci-cd.md, step 6). git gets
# the directory through cd, not -C: on Git Bash with MSYS_NO_PATHCONV=1 a
# native git cannot resolve a /tmp/... argument.
find_workflows() {
  local top
  if [[ -d $TF_DIR/.github/workflows ]]; then
    printf '%s\n' "$TF_DIR/.github/workflows"
  elif top=$(cd "$TF_DIR" && git rev-parse --show-toplevel 2>/dev/null) && [[ -d $top/.github/workflows ]]; then
    printf '%s\n' "$top/.github/workflows"
  fi
}
WORKFLOWS=$(find_workflows)
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/scripts-tests.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT

# Never let inherited settings reach the scripts under test: a real tool path
# in TERRAFORM (exported by the Makefile) or DRY_RUN=0 must not leak in, and a
# child make must not inherit flags from a parent `make test`.
unset TERRAFORM KUBECTL AWS HELM DOCKER DRY_RUN MAKEFLAGS MFLAGS MAKELEVEL \
  KARPENTER_VERSION BOTTLEROCKET_VERSION KIND_NODE_IMAGE VERIFY_TIMEOUT CI_WORKFLOW

# --- assertions (they run inside a test's subshell, so `exit` fails the test) --

fail() { printf '    %s\n' "$@" >&2; exit 1; }
skip() { printf '    %s\n' "$*" >&2; exit 77; }

show() { sed 's/^/    | /' "$1" >&2; }

assert_status() { # expected actual
  [[ $1 == "$2" ]] || fail "expected exit status $1, got $2"
}

assert_contains() { # file text
  grep -qF -- "$2" "$1" || { show "$1"; fail "expected to find: $2"; }
}

assert_not_contains() { # file text
  if grep -qF -- "$2" "$1"; then show "$1"; fail "did not expect to find: $2"; fi
}

assert_matches() { # file extended-regex
  grep -qE -- "$2" "$1" || { show "$1"; fail "expected a line matching: $2"; }
}

assert_count() { # file text expected-count
  local n
  n=$(grep -cF -- "$2" "$1" || true)
  [[ $n == "$3" ]] || { show "$1"; fail "expected '$2' $3 time(s), found $n"; }
}

assert_order() { # file text... : the texts appear on lines in this order
  local file=$1 prev=0 prev_text="(start)" text n
  shift
  for text in "$@"; do
    n=$(awk -v s="$text" -v after="$prev" 'NR > after && index($0, s) { print NR; exit }' "$file")
    [[ -n $n ]] || { show "$file"; fail "'$text' not found after '$prev_text' (line $prev)"; }
    prev=$n prev_text=$text
  done
}

# --- stubs --------------------------------------------------------------------

# Creates stub executables in $STUB_BIN and points both PATH and the tool
# variables the scripts read at them, so a real binary can never be reached.
setup_stubs() {
  STUB_BIN="$TEST_TMP/bin"
  STUB_LOG="$TEST_TMP/calls.log"
  mkdir -p "$STUB_BIN"
  : >"$STUB_LOG"
  export STUB_LOG PATH="$STUB_BIN:$PATH"
  export TERRAFORM="$STUB_BIN/terraform" KUBECTL="$STUB_BIN/kubectl" AWS="$STUB_BIN/aws"
  stub terraform 'case "$*" in
  "output -raw cluster_name") printf eks-karpenter-poc ;;
  "output -raw region") printf us-east-1 ;;
esac'
  stub kubectl
  stub aws
}

# stub NAME [BODY]: an executable that appends "NAME ARGS" to $STUB_LOG, then
# runs BODY (shell code; "$@" holds the arguments).
stub() {
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'printf "%%s\\n" "%s $*" >>"$STUB_LOG"\n' "$1"
    printf '%s\n' "${2:-:}"
  } >"$STUB_BIN/$1"
  chmod +x "$STUB_BIN/$1"
}

# `aws eks update-kubeconfig ... --kubeconfig FILE` writes a marker into FILE;
# the kubectl stub refuses to run unless KUBECONFIG points at that file.
AWS_WRITES_KUBECONFIG='if [[ "$1 $2" == "eks update-kubeconfig" ]]; then
  while (($#)); do [[ $1 == --kubeconfig ]] && echo stub-kubeconfig >"$2"; shift; done
fi'
KUBECTL_REQUIRES_STACK_KUBECONFIG='grep -q stub-kubeconfig "${KUBECONFIG:?KUBECONFIG not set}" || { echo "wrong kubeconfig" >&2; exit 97; }'
KUBECTL_KARPENTER_INSTALLED='case "$*" in
  "get crd nodepools.karpenter.sh"*) echo customresourcedefinition.apiextensions.k8s.io/nodepools.karpenter.sh ;;
esac'

# --- teardown.sh ---------------------------------------------------------------

test_teardown_order() {
  setup_stubs
  local out="$TEST_TMP/out" status=0
  DRY_RUN=1 bash "$SCRIPTS/teardown.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_order "$out" \
    "+ $AWS eks describe-cluster --name eks-karpenter-poc --region us-east-1" \
    "+ $AWS eks update-kubeconfig --region us-east-1 --name eks-karpenter-poc" \
    "+ $KUBECTL delete -f examples/" \
    "+ $KUBECTL delete nodepools" \
    "+ $KUBECTL get nodeclaims" \
    "+ $TERRAFORM destroy"
  assert_count "$out" "+ $TERRAFORM destroy" 1
  # A dry run reads the Terraform outputs and executes nothing else.
  assert_not_contains "$STUB_LOG" "kubectl "
  assert_not_contains "$STUB_LOG" "aws "
  assert_not_contains "$STUB_LOG" "terraform destroy"
}

test_teardown_waits_for_nodeclaims_before_destroy() {
  setup_stubs
  stub aws "$AWS_WRITES_KUBECONFIG"
  # Two polls still see a NodeClaim, the third sees none.
  stub kubectl "$KUBECTL_REQUIRES_STACK_KUBECONFIG
$KUBECTL_KARPENTER_INSTALLED"'
case "$*" in
  "get nodeclaims.karpenter.sh"*)
    (($(grep -c "get nodeclaims" "$STUB_LOG") > 2)) || echo nodeclaim.karpenter.sh/graviton-abc12 ;;
esac'
  local out="$TEST_TMP/out" status=0
  POLL_INTERVAL=0 bash "$SCRIPTS/teardown.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_order "$STUB_LOG" \
    "terraform output -raw cluster_name" \
    "aws eks update-kubeconfig --region us-east-1 --name eks-karpenter-poc" \
    "kubectl delete -f examples/" \
    "kubectl delete nodepools.karpenter.sh --all" \
    "kubectl get nodeclaims" \
    "terraform destroy"
  assert_count "$STUB_LOG" "get nodeclaims" 3
  assert_count "$STUB_LOG" "terraform destroy" 1
  [[ $(tail -n 1 "$STUB_LOG") == "terraform destroy" ]] || { show "$STUB_LOG"; fail "terraform destroy must be the last call"; }
}

test_teardown_never_destroys_while_nodeclaims_remain() {
  setup_stubs
  stub aws "$AWS_WRITES_KUBECONFIG"
  stub kubectl "$KUBECTL_KARPENTER_INSTALLED"'
case "$*" in
  "get nodeclaims.karpenter.sh"*) echo nodeclaim.karpenter.sh/x86-stuck1 ;;
esac'
  local out="$TEST_TMP/out" status=0
  NODECLAIM_TIMEOUT=0 POLL_INTERVAL=0 bash "$SCRIPTS/teardown.sh" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "Timed out"
  assert_contains "$out" "nodeclaim.karpenter.sh/x86-stuck1"
  assert_not_contains "$STUB_LOG" "terraform destroy"
}

test_teardown_skips_kubernetes_cleanup_without_cluster() {
  setup_stubs
  stub terraform '[[ $1 != output ]] || { echo "Error: No outputs found" >&2; exit 1; }'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/teardown.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_contains "$STUB_LOG" "terraform destroy"
  assert_not_contains "$STUB_LOG" "kubectl "
  assert_not_contains "$STUB_LOG" "aws "
}

# Re-run after a partial destroy: Terraform state still names the cluster, but
# EKS no longer has it. Nothing is left to drain, so go straight to destroy.
test_teardown_skips_kubernetes_steps_when_cluster_is_gone() {
  setup_stubs
  stub aws 'if [[ "$1 $2" == "eks describe-cluster" ]]; then
  echo "An error occurred (ResourceNotFoundException) when calling the DescribeCluster operation: No cluster found for name: eks-karpenter-poc." >&2
  exit 254
fi'
  stub kubectl 'echo "kubectl must not run" >&2; exit 97'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/teardown.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_contains "$out" "Cluster eks-karpenter-poc no longer exists"
  assert_contains "$STUB_LOG" "aws eks describe-cluster --name eks-karpenter-poc --region us-east-1"
  assert_not_contains "$STUB_LOG" "update-kubeconfig"
  assert_not_contains "$STUB_LOG" "kubectl "
  assert_count "$STUB_LOG" "terraform destroy" 1
}

# Any other describe-cluster error (credentials, permissions, throttling) says
# nothing about the cluster: stop rather than destroy with nodes still running.
test_teardown_stops_when_cluster_check_fails() {
  setup_stubs
  stub aws 'if [[ "$1 $2" == "eks describe-cluster" ]]; then
  echo "An error occurred (AccessDeniedException) when calling the DescribeCluster operation: not authorized" >&2
  exit 254
fi'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/teardown.sh" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "AccessDeniedException"
  assert_not_contains "$STUB_LOG" "kubectl "
  assert_not_contains "$STUB_LOG" "terraform destroy"
}

test_teardown_skips_nodepools_without_karpenter_crds() {
  setup_stubs
  stub aws "$AWS_WRITES_KUBECONFIG"
  stub kubectl "$KUBECTL_REQUIRES_STACK_KUBECONFIG" # `get crd` prints nothing
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/teardown.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_order "$STUB_LOG" "kubectl delete -f examples/" "terraform destroy"
  assert_not_contains "$STUB_LOG" "delete nodepools"
}

# --- ensure-spot-slr.sh --------------------------------------------------------

test_spot_slr_checks_before_create() {
  setup_stubs
  local out="$TEST_TMP/out" status=0
  DRY_RUN=1 bash "$SCRIPTS/ensure-spot-slr.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_order "$out" \
    "+ $AWS iam get-role --role-name AWSServiceRoleForEC2Spot" \
    "+ $AWS iam create-service-linked-role --aws-service-name spot.amazonaws.com"
  assert_not_contains "$STUB_LOG" "aws "
}

test_spot_slr_left_alone_when_present() {
  setup_stubs
  stub aws 'echo arn:aws:iam::123456789012:role/aws-service-role/spot.amazonaws.com/AWSServiceRoleForEC2Spot'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/ensure-spot-slr.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_contains "$STUB_LOG" "aws iam get-role --role-name AWSServiceRoleForEC2Spot"
  assert_not_contains "$STUB_LOG" "create-service-linked-role"
}

test_spot_slr_created_when_missing() {
  setup_stubs
  stub aws 'if [[ $2 == get-role ]]; then
  echo "An error occurred (NoSuchEntity) when calling the GetRole operation: The role with name AWSServiceRoleForEC2Spot cannot be found." >&2
  exit 254
fi'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/ensure-spot-slr.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_order "$STUB_LOG" \
    "aws iam get-role --role-name AWSServiceRoleForEC2Spot" \
    "aws iam create-service-linked-role --aws-service-name spot.amazonaws.com"
}

test_spot_slr_tolerates_concurrent_creation() {
  setup_stubs
  stub aws 'case $2 in
  get-role) echo "An error occurred (NoSuchEntity) when calling the GetRole operation" >&2; exit 254 ;;
  create-service-linked-role) echo "An error occurred (InvalidInput) when calling the CreateServiceLinkedRole operation: Service role name AWSServiceRoleForEC2Spot has been taken in this account, please try a different suffix." >&2; exit 254 ;;
esac'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/ensure-spot-slr.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
}

test_spot_slr_fails_on_unexpected_error() {
  setup_stubs
  stub aws 'echo "An error occurred (AccessDenied) when calling the GetRole operation: not authorized" >&2; exit 254'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/ensure-spot-slr.sh" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "AccessDenied"
  assert_not_contains "$STUB_LOG" "create-service-linked-role"
}

# --- demo.sh -------------------------------------------------------------------

test_demo_applies_namespace_first_and_waits() {
  setup_stubs
  local out="$TEST_TMP/out" status=0
  DRY_RUN=1 bash "$SCRIPTS/demo.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_order "$out" \
    "+ $KUBECTL apply -f examples/namespace.yaml" \
    "+ $KUBECTL apply -f examples/" \
    "--timeout=10m" \
    "+ $KUBECTL get nodes -L kubernetes.io/arch,karpenter.sh/capacity-type,node.kubernetes.io/instance-type" \
    "logs"
  assert_not_contains "$STUB_LOG" "kubectl "
}

# --- plan-fingerprint.sh -------------------------------------------------------

# A plan as `terraform show -json` prints it, with these resource_changes.
plan_json() { printf '{"format_version":"1.2","resource_changes":[%s]}' "$1"; }

FP_CREATE='{"address":"aws_sqs_queue.q","change":{"actions":["create"],"before":null,"after":{"name":"q","tags":{"a":"1","b":"2"}},"after_unknown":{"arn":true}}}'
FP_NOOP='{"address":"aws_iam_role.r","change":{"actions":["no-op"],"before":{"name":"r"},"after":{"name":"r"},"after_unknown":{}}}'
FP_READ='{"address":"data.aws_ssm_parameter.p","change":{"actions":["read"],"before":null,"after":{"value":"x"},"after_unknown":{"value":true}}}'

# The fingerprint of a plan whose `terraform show -json tfplan` is $1.
fingerprint() {
  printf '%s' "$1" >"$TEST_TMP/plan.json"
  PLAN_JSON="$TEST_TMP/plan.json" bash "$SCRIPTS/plan-fingerprint.sh" tfplan
}

test_plan_fingerprint_ignores_no_op_and_read() {
  setup_stubs
  stub terraform '[[ "$*" == "show -json tfplan" ]] || exit 9; cat "$PLAN_JSON"'
  local a b
  a=$(fingerprint "$(plan_json "$FP_CREATE")") || fail "plan-fingerprint.sh failed"
  [[ $a =~ ^[0-9a-f]{64}$ ]] || fail "expected a SHA-256 hex digest, got: $a"
  b=$(fingerprint "$(plan_json "$FP_NOOP,$FP_CREATE,$FP_READ")") || fail "plan-fingerprint.sh failed"
  [[ $a == "$b" ]] || fail "no-op and read entries must not change the fingerprint"
}

test_plan_fingerprint_changes_with_the_planned_changes() {
  setup_stubs
  stub terraform 'cat "$PLAN_JSON"'
  local base other
  base=$(fingerprint "$(plan_json "$FP_CREATE")") || fail "plan-fingerprint.sh failed"
  # Key order is not a change: the same plan serialized differently.
  other=$(fingerprint "$(plan_json "${FP_CREATE/'"a":"1","b":"2"'/'"b":"2","a":"1"'}")")
  [[ $other == "$base" ]] || fail "reordered JSON keys changed the fingerprint"
  for other in "${FP_CREATE/'"a":"1"'/'"a":"9"'}" \
    "${FP_CREATE/'["create"]'/'["delete","create"]'}" \
    "${FP_CREATE/'"arn":true'/'"arn":true,"id":true'}" \
    "${FP_CREATE/aws_sqs_queue.q/aws_sqs_queue.other}" \
    "$FP_CREATE,${FP_CREATE/aws_sqs_queue.q/aws_sqs_queue.second}"; do
    [[ $(fingerprint "$(plan_json "$other")") != "$base" ]] || fail "the fingerprint missed a change: $other"
  done
}

test_plan_fingerprint_fails_without_a_readable_plan() {
  setup_stubs
  stub terraform 'echo "Error: Failed to read the given file as a state or plan file" >&2; exit 1'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/plan-fingerprint.sh" tfplan >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  if grep -qE '^[0-9a-f]{64}$' "$out"; then show "$out"; fail "printed a fingerprint for a plan it could not read"; fi
}

# --- verify.sh -----------------------------------------------------------------

test_verify_checks_controller_then_nodeclasses_then_nodepools() {
  setup_stubs
  local out="$TEST_TMP/out" status=0
  DRY_RUN=1 bash "$SCRIPTS/verify.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_order "$out" \
    "+ $KUBECTL -n kube-system rollout status deployment/karpenter --timeout=5m" \
    "+ $KUBECTL wait --for=condition=Ready ec2nodeclasses.karpenter.k8s.aws --all --timeout=5m" \
    "+ $KUBECTL wait --for=condition=Ready nodepools.karpenter.sh --all --timeout=5m"
  assert_not_contains "$STUB_LOG" "kubectl "
}

test_verify_passes_when_everything_is_ready() {
  setup_stubs
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/verify.sh" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_order "$STUB_LOG" \
    "kubectl -n kube-system rollout status deployment/karpenter" \
    "kubectl wait --for=condition=Ready ec2nodeclasses.karpenter.k8s.aws --all" \
    "kubectl wait --for=condition=Ready nodepools.karpenter.sh --all"
  assert_not_contains "$STUB_LOG" "status.conditions"
}

# An EC2NodeClass that is not Ready: print why, and stop.
test_verify_fails_and_prints_the_conditions() {
  setup_stubs
  stub kubectl 'case "$*" in
  "wait --for=condition=Ready ec2nodeclasses.karpenter.k8s.aws"*)
    echo "error: timed out waiting for the condition on ec2nodeclasses/default" >&2; exit 1 ;;
  "get ec2nodeclasses.karpenter.k8s.aws"*"status.conditions"*)
    printf "EC2NodeClass/default\n  AMIsReady=False  AMINotFound: no AMI found\n  SubnetsReady=True\n" ;;
esac'
  local out="$TEST_TMP/out" status=0
  VERIFY_TIMEOUT=1s bash "$SCRIPTS/verify.sh" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "timed out waiting for the condition on ec2nodeclasses/default"
  assert_contains "$out" "AMIsReady=False  AMINotFound: no AMI found"
  assert_contains "$STUB_LOG" "kubectl wait --for=condition=Ready ec2nodeclasses.karpenter.k8s.aws --all --timeout=1s"
  assert_contains "$STUB_LOG" "kubectl get nodepools.karpenter.sh"
  # Fail fast: a NodePool cannot be Ready without its EC2NodeClass.
  assert_not_contains "$STUB_LOG" "wait --for=condition=Ready nodepools"
}

test_verify_fails_when_the_controller_does_not_roll_out() {
  setup_stubs
  stub kubectl 'case "$*" in
  *"rollout status deployment/karpenter"*) echo "error: timed out waiting for the rollout" >&2; exit 1 ;;
esac'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/verify.sh" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "timed out waiting for the rollout"
  assert_matches "$STUB_LOG" "kubectl -n kube-system get deployments.apps .*status.conditions"
  assert_not_contains "$STUB_LOG" "kubectl wait"
}

# --- check-images.sh (and validate-manifests.sh, which runs it) -----------------

DIGEST=sha256:4f7e2a9c4f7e2a9c4f7e2a9c4f7e2a9c4f7e2a9c4f7e2a9c4f7e2a9c4f7e2a9c

# An image index as `docker buildx imagetools inspect --raw` prints it.
image_index() { # os/arch...
  local p entries=() IFS=,
  for p in "$@"; do
    entries+=("{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"$DIGEST\",\"platform\":{\"os\":\"${p%/*}\",\"architecture\":\"${p#*/}\"}}")
  done
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}\n' "${entries[*]}"
}

manifest_with_image() { # file image
  cat >"$1" <<EOF
apiVersion: apps/v1
kind: Deployment
spec:
  template:
    spec:
      containers:
        - name: app
          image: $2
EOF
}

# A docker stub whose `buildx imagetools inspect --raw` prints $INSPECT_OUTPUT.
stub_image_inspector() { # inspect-output
  printf '%s\n' "$1" >"$TEST_TMP/inspect.json"
  export INSPECT_OUTPUT="$TEST_TMP/inspect.json"
  stub docker '[[ "$1 $2 $3 $4" == "buildx imagetools inspect --raw" ]] || exit 9; cat "$INSPECT_OUTPUT"'
}

test_check_images_accepts_a_multi_arch_image_pinned_by_digest() {
  setup_stubs
  stub_image_inspector "$(image_index linux/amd64 linux/arm64 unknown/unknown)"
  manifest_with_image "$TEST_TMP/app.yaml" "registry.example/app:1.0@$DIGEST"
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/check-images.sh" "$TEST_TMP/app.yaml" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_contains "$STUB_LOG" "docker buildx imagetools inspect --raw registry.example/app:1.0@$DIGEST"
}

test_check_images_rejects_a_single_architecture_index() {
  setup_stubs
  stub_image_inspector "$(image_index linux/amd64)"
  manifest_with_image "$TEST_TMP/app.yaml" "registry.example/app:1.0@$DIGEST"
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/check-images.sh" "$TEST_TMP/app.yaml" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "registry.example/app:1.0@$DIGEST"
  assert_contains "$out" "linux/arm64"
}

test_check_images_rejects_a_single_platform_manifest() {
  setup_stubs
  stub_image_inspector '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"digest":"sha256:0"},"layers":[]}'
  manifest_with_image "$TEST_TMP/app.yaml" "registry.example/app:1.0@$DIGEST"
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/check-images.sh" "$TEST_TMP/app.yaml" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "not a multi-arch image index"
}

test_check_images_rejects_a_tag_without_digest() {
  setup_stubs
  stub_image_inspector "$(image_index linux/amd64 linux/arm64)"
  manifest_with_image "$TEST_TMP/app.yaml" '"registry.example/app:1.0"'
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/check-images.sh" "$TEST_TMP/app.yaml" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "registry.example/app:1.0 is not pinned by digest"
  assert_not_contains "$STUB_LOG" "docker "
}

# The examples are checked before any time goes into a kind cluster.
test_validate_manifests_checks_example_images_before_kind() {
  setup_stubs
  stub_image_inspector "$(image_index linux/amd64)"
  stub kind
  stub helm
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/validate-manifests.sh" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "linux/arm64"
  assert_contains "$STUB_LOG" "docker buildx imagetools inspect --raw public.ecr.aws/"
  assert_not_contains "$STUB_LOG" "kind "
}

# --- pinned versions -----------------------------------------------------------

# The string default of a variable in variables.tf.
tf_default() { # variable
  awk -v name="$1" '
    $0 ~ "^variable \"" name "\"" { on = 1; next }
    on && /^}/ { exit }
    on && /^  default *= *"/ { sub(/^  default *= *"/, ""); sub(/".*/, ""); print; exit }' "$TF_DIR/variables.tf"
}

# A key of the top-level env of a workflow.
workflow_env() { # workflow key
  sed -nE "s/^  $2: *\"?([^\"]*)\"?\$/\1/p" "$1"
}

test_validate_manifests_reads_versions_from_variables() {
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/validate-manifests.sh" --versions >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_contains "$out" "KARPENTER_VERSION=$(tf_default karpenter_version)"
  assert_contains "$out" "BOTTLEROCKET_VERSION=$(tf_default bottlerocket_version)"
  status=0
  KARPENTER_VERSION=9.9.9 BOTTLEROCKET_VERSION=v9.9.9 bash "$SCRIPTS/validate-manifests.sh" --versions >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
  assert_contains "$out" "KARPENTER_VERSION=9.9.9"
  assert_contains "$out" "BOTTLEROCKET_VERSION=v9.9.9"
}

# variables.tf is the one source of the pinned versions; every other place
# that repeats one must agree with it.
test_pinned_versions_agree() {
  local karpenter bottlerocket kubernetes v f out="$TEST_TMP/versions" chart="$TF_DIR/charts/karpenter-nodepools/Chart.yaml"
  karpenter=$(tf_default karpenter_version)
  bottlerocket=$(tf_default bottlerocket_version)
  kubernetes=$(tf_default kubernetes_version)
  [[ -n $karpenter && -n $bottlerocket && -n $kubernetes ]] ||
    fail "cannot read karpenter_version, bottlerocket_version and kubernetes_version from variables.tf"
  [[ -f $WORKFLOWS/ci.yml && -f $WORKFLOWS/deploy.yml ]] || fail "workflows not found"

  # The chart's example AMI alias (CI's helm lint, the Makefile's CHART_VALUES).
  for f in "$WORKFLOWS/ci.yml" "$TF_DIR/Makefile"; do
    v=$(grep -oE 'bottlerocket@v[0-9]+\.[0-9]+\.[0-9]+' "$f" | sort -u)
    [[ $v == "bottlerocket@$bottlerocket" ]] || fail "$(basename "$f"): AMI alias '$v', variables.tf has bottlerocket@$bottlerocket"
  done

  if grep -q '^appVersion:' "$chart"; then
    v=$(sed -nE 's/^appVersion: *"?([^"]*)"?$/\1/p' "$chart")
    [[ $v == "$karpenter" ]] || fail "Chart.yaml appVersion $v, variables.tf karpenter_version $karpenter"
  fi

  bash "$SCRIPTS/validate-manifests.sh" --versions >"$out" 2>&1 || { show "$out"; fail "validate-manifests.sh --versions failed"; }
  assert_contains "$out" "KARPENTER_VERSION=$karpenter"
  assert_contains "$out" "BOTTLEROCKET_VERSION=$bottlerocket"
  assert_matches "$out" "^KIND_NODE_IMAGE=kindest/node:v${kubernetes//./\\.}\.[0-9]+@sha256:[0-9a-f]{64}$"

  v=$(workflow_env "$WORKFLOWS/ci.yml" TERRAFORM_VERSION)
  [[ -n $v && $v == "$(workflow_env "$WORKFLOWS/deploy.yml" TERRAFORM_VERSION)" ]] ||
    fail "TERRAFORM_VERSION differs between ci.yml ($v) and deploy.yml ($(workflow_env "$WORKFLOWS/deploy.yml" TERRAFORM_VERSION))"

  # The Terraform tests pin the same values.
  for v in "\"$karpenter\"" "\"bottlerocket@$bottlerocket\"" "\"$kubernetes\""; do
    grep -qF -- "$v" "$TF_DIR"/tests/*.tftest.hcl || fail "no tests/*.tftest.hcl asserts $v"
  done
}

# --- check-tool-versions.sh ----------------------------------------------------

# What `terraform version`, `tflint --version` and `helm version --short` print
# for the versions ci.yml pins (CI_TERRAFORM, CI_TFLINT, CI_HELM).
ci_tool_versions() {
  [[ -f $WORKFLOWS/ci.yml ]] || fail "ci.yml not found"
  CI_TERRAFORM=$(workflow_env "$WORKFLOWS/ci.yml" TERRAFORM_VERSION)
  CI_TFLINT=$(workflow_env "$WORKFLOWS/ci.yml" TFLINT_VERSION)
  CI_HELM=$(workflow_env "$WORKFLOWS/ci.yml" HELM_VERSION)
  [[ -n $CI_TERRAFORM && -n $CI_TFLINT && -n $CI_HELM ]] || fail "ci.yml must set TERRAFORM_VERSION, TFLINT_VERSION and HELM_VERSION"
  TERRAFORM_OUT=$(printf 'Terraform v%s\non linux_amd64' "${CI_TERRAFORM#v}")
  TFLINT_OUT=$(printf 'TFLint version %s\n+ ruleset.aws (0.50.0)' "${CI_TFLINT#v}")
  HELM_OUT="v${CI_HELM#v}+g0123abc"
}

test_tool_versions_pass_when_they_match_ci() {
  ci_tool_versions
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/check-tool-versions.sh" terraform "$TERRAFORM_OUT" tflint "$TFLINT_OUT" helm "$HELM_OUT" >"$out" 2>&1 || status=$?
  assert_status 0 "$status"
}

# Every mismatch is reported, with the version CI uses and where it is set.
test_tool_versions_report_every_mismatch() {
  ci_tool_versions
  local out="$TEST_TMP/out" status=0
  bash "$SCRIPTS/check-tool-versions.sh" terraform "Terraform v1.0.0" tflint "$TFLINT_OUT" \
    helm "bash: helm: command not found" >"$out" 2>&1 || status=$?
  [[ $status != 0 ]] || { show "$out"; fail "expected a non-zero exit status"; }
  assert_contains "$out" "terraform 1.0.0"
  assert_contains "$out" "${CI_TERRAFORM#v}"
  assert_contains "$out" "TERRAFORM_VERSION"
  assert_contains "$out" "helm: no version found"
  assert_contains "$out" "HELM_VERSION"
  assert_not_contains "$out" "TFLINT_VERSION"
}

make_n() { # target... : `make -n` output in $TEST_TMP/make.out
  command -v make >/dev/null 2>&1 || skip "make is not installed"
  (cd "$TF_DIR" && make -n "$@") >"$TEST_TMP/make.out" 2>&1 || { show "$TEST_TMP/make.out"; fail "make -n $* failed"; }
}

test_make_up_runs_init_apply_kubeconfig_verify() {
  make_n up
  assert_order "$TEST_TMP/make.out" \
    "terraform init -input=false -backend-config=backend.hcl" \
    "terraform apply" \
    "aws eks update-kubeconfig" \
    "scripts/verify.sh"
}

# The tools `make ci` runs in containers use the images CI runs.
test_makefile_images_match_ci() {
  local ci_images make_images image
  [[ -f $WORKFLOWS/ci.yml ]] || fail "ci.yml not found"
  ci_images=$(sed -nE 's/^  ([A-Z_]+_IMAGE): *(.+)$/\1=\2/p' "$WORKFLOWS/ci.yml" | sort)
  make_images=$(sed -nE 's/^([A-Z_]+_IMAGE) *\?= *(.+)$/\1=\2/p' "$TF_DIR/Makefile" | sort)
  [[ -n $ci_images ]] || fail "ci.yml sets no *_IMAGE"
  [[ $ci_images == "$make_images" ]] ||
    fail "the Makefile's default images differ from ci.yml's env:" "ci.yml:" "$ci_images" "Makefile:" "$make_images"
  make_n lint test security
  for image in $ci_images; do
    assert_contains "$TEST_TMP/make.out" "${image#*=}"
  done
}

# `make ci` is every CI check, actionlint included, after the tool versions.
test_make_ci_checks_tool_versions_first_and_runs_actionlint() {
  local workflows=.github/workflows # repository-relative, as actionlint gets them
  [[ -n $WORKFLOWS ]] || fail "workflows not found"
  [[ $WORKFLOWS != "$TF_DIR/.github/workflows" ]] || workflows="$(basename "$TF_DIR")/.github/workflows"
  make_n ci
  assert_order "$TEST_TMP/make.out" "scripts/check-tool-versions.sh" "terraform fmt -check"
  assert_matches "$TEST_TMP/make.out" "actionlint.* $workflows/ci\.yml $workflows/deploy\.yml"
}

test_make_bootstrap_ensures_slr_first() {
  make_n bootstrap
  assert_order "$TEST_TMP/make.out" \
    "scripts/ensure-spot-slr.sh" \
    "terraform -chdir=bootstrap init" \
    "terraform -chdir=bootstrap apply"
}

test_make_down_goes_through_teardown_script() {
  make_n down
  assert_contains "$TEST_TMP/make.out" "scripts/teardown.sh"
  assert_not_contains "$TEST_TMP/make.out" "destroy"
}

test_make_help_lists_targets() {
  command -v make >/dev/null 2>&1 || skip "make is not installed"
  local out="$TEST_TMP/help.out" target
  (cd "$TF_DIR" && make) >"$out" 2>&1 || { show "$out"; fail "make (default goal) failed"; }
  for target in bootstrap init plan apply up kubeconfig verify down demo demo-clean \
    fmt fmt-check validate lint test validate-k8s render security tool-versions ci help; do
    assert_matches "$out" "^  $target +[A-Z]"
  done
}

# --- CI/CD workflows -----------------------------------------------------------

workflow_files() { # fails the test unless both workflows exist
  local f
  [[ -n $WORKFLOWS ]] || fail "no workflows in terraform/.github/workflows/ or <repository root>/.github/workflows/"
  for f in ci.yml deploy.yml; do
    [[ -f $WORKFLOWS/$f ]] || fail "missing workflow: $WORKFLOWS/$f"
  done
  printf '%s\n' "$WORKFLOWS/ci.yml" "$WORKFLOWS/deploy.yml"
}

test_workflows_pin_actions_by_sha() {
  local files f uses
  files=$(workflow_files) || exit 1
  for f in $files; do
    uses=$(grep -E '^[[:space:]-]*uses:' "$f" || true)
    [[ -n $uses ]] || fail "$(basename "$f") uses no actions"
    # owner/repo[/path]@<40-hex SHA> # vX.Y.Z
    if grep -vE 'uses: [A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$uses"; then
      fail "$(basename "$f"): the actions above are not pinned to a commit SHA with a '# vX.Y.Z' comment"
    fi
  done
}

test_workflows_default_to_read_only_token() {
  local files f
  files=$(workflow_files) || exit 1
  for f in $files; do
    awk 'prev == "permissions:" && $0 == "  contents: read" { ok = 1 } { prev = $0 } END { exit !ok }' "$f" ||
      fail "$(basename "$f") needs a top-level 'permissions: contents: read'"
  done
}

test_ci_runs_every_check() {
  local ci check
  ci=$(workflow_files | head -n 1) || exit 1
  for check in "terraform fmt -check" "terraform validate" "terraform test" "tflint --recursive" \
    "checkov" "upload-sarif" "helm lint --strict" "helm-unittest" "scripts/validate-manifests.sh" \
    "shellcheck" "scripts/tests/run.sh" "actionlint" "gitleaks" "fetch-depth: 0"; do
    assert_contains "$ci" "$check"
  done
}

test_deploy_jobs_skip_without_aws_vars() {
  local deploy
  deploy=$(workflow_files | tail -n 1) || exit 1
  assert_contains "$deploy" "vars.AWS_PLAN_ROLE_ARN != ''"
  assert_contains "$deploy" "vars.AWS_APPLY_ROLE_ARN != ''"
  assert_contains "$deploy" "vars.TF_STATE_BUCKET != ''"
}

test_apply_uses_production_environment() {
  local deploy apply="$TEST_TMP/apply"
  deploy=$(workflow_files | tail -n 1) || exit 1
  job_block "$deploy" apply >"$apply"
  assert_contains "$apply" "environment: production"
}

# The plan job never takes the state lock, so the plan role needs no write
# access to the state bucket; the apply job locks for its plan and its apply.
test_plan_runs_without_state_lock() {
  local deploy plan="$TEST_TMP/plan" apply="$TEST_TMP/apply"
  deploy=$(workflow_files | tail -n 1) || exit 1
  job_block "$deploy" plan >"$plan"
  job_block "$deploy" apply >"$apply"
  assert_contains "$plan" "terraform plan -lock=false "
  assert_not_contains "$apply" "-lock=false"
  assert_matches "$apply" "terraform plan .*-lock-timeout="
  assert_matches "$apply" "terraform apply .*-lock-timeout="
}

# Reviewers approve a plan: a push to main is planned by the plan job, which
# reports whether anything changes and the fingerprint of the changes. The
# apply job waits for it and runs only when there is something to apply.
test_deploy_plans_the_push_before_the_apply() {
  local deploy plan="$TEST_TMP/plan" apply="$TEST_TMP/apply" step="$TEST_TMP/step"
  deploy=$(workflow_files | tail -n 1) || exit 1
  job_block "$deploy" plan >"$plan"
  job_block "$deploy" apply >"$apply"
  assert_contains "$plan" "github.event_name == 'push' && github.ref == 'refs/heads/main'"
  assert_contains "$plan" "-detailed-exitcode"
  assert_contains "$plan" "-out=tfplan"
  assert_contains "$plan" 'changes: ${{ steps.plan.outputs.changes }}'
  assert_contains "$plan" 'changes_hash: ${{ steps.plan.outputs.changes_hash }}'
  assert_matches "$apply" "^    needs: (plan|\[plan\])$"
  assert_contains "$apply" "needs.plan.outputs.changes == 'true'"
  # Only pull requests get the plan comment.
  step_block "$plan" "actions/github-script@" >"$step"
  assert_contains "$step" "if: github.event_name == 'pull_request'"
}

# What reviewers read before they approve the production deployment.
test_plan_job_writes_the_summary() {
  local deploy plan="$TEST_TMP/plan" step="$TEST_TMP/step"
  deploy=$(workflow_files | tail -n 1) || exit 1
  job_block "$deploy" plan >"$plan"
  assert_contains "$plan" "terraform show -no-color tfplan"
  step_block "$plan" 'GITHUB_STEP_SUMMARY' >"$step"
  [[ -s $step ]] || { show "$plan"; fail "no step of the plan job writes \$GITHUB_STEP_SUMMARY"; }
  assert_contains "$step" "truncated"
  assert_contains "$step" "CHANGES_HASH"
}

# The apply job applies what was reviewed or nothing: it plans again with the
# lock, compares that plan's fingerprint with the reviewed one, and applies its
# saved plan file, never a fresh `apply -auto-approve`. Both jobs compute the
# fingerprint with the same script.
test_apply_applies_the_reviewed_plan() {
  local deploy apply="$TEST_TMP/apply" step="$TEST_TMP/step"
  deploy=$(workflow_files | tail -n 1) || exit 1
  job_block "$deploy" apply >"$apply"
  assert_not_contains "$deploy" "-auto-approve"
  assert_matches "$apply" "terraform apply -input=false .*tfplan$"
  assert_count "$deploy" "bash scripts/plan-fingerprint.sh tfplan" 2
  assert_order "$apply" "terraform plan " "bash scripts/plan-fingerprint.sh tfplan" "terraform apply "
  step_block "$apply" "plan-fingerprint.sh" >"$step"
  assert_contains "$step" "needs.plan.outputs.changes_hash"
  assert_contains "$step" "re-run"
  assert_contains "$step" "exit 1"
}

# A deploy is done when it is verified live, not when Terraform returns.
test_apply_verifies_the_deploy() {
  local deploy apply="$TEST_TMP/apply"
  deploy=$(workflow_files | tail -n 1) || exit 1
  job_block "$deploy" apply >"$apply"
  assert_order "$apply" "terraform apply " "aws eks update-kubeconfig" "bash scripts/verify.sh"
}

test_apply_runs_one_at_a_time() {
  local deploy
  deploy=$(workflow_files | tail -n 1) || exit 1
  assert_order "$deploy" "concurrency:" "group: terraform-apply" "cancel-in-progress: false"
}

# The lines of one job (two-space indent under `jobs:`).
job_block() { # workflow job
  awk -v job="  $2:" '
    $0 == job { on = 1; print; next }
    on && /^  [A-Za-z0-9_-]+:/ { exit }
    on { print }' "$1"
}

# The lines of the step that contains TEXT (steps start with "      - ").
step_block() { # file text
  awk -v s="$2" '
    /^      - / { if (found) { printf "%s", buf; done = 1; exit } buf = "" }
    { buf = buf $0 "\n" }
    index($0, s) { found = 1 }
    END { if (found && !done) printf "%s", buf }' "$1"
}

# Code scanning in a private repository needs GitHub Code Security; without it
# the SARIF upload fails. The scan step already fails the job on findings, so
# the upload must not.
test_sarif_upload_does_not_block_ci() {
  local ci job="$TEST_TMP/checkov-job" step="$TEST_TMP/upload-step"
  ci=$(workflow_files | head -n 1) || exit 1
  job_block "$ci" checkov >"$job"
  assert_contains "$job" "security-events: write"
  assert_contains "$job" "actions: read"
  step_block "$job" "upload-sarif@" >"$step"
  assert_contains "$step" "continue-on-error: true"
}

# The path filters of one event, in order; "!" marks an exclusion.
event_paths() { # workflow event
  local pattern
  awk -v event="  $2:" '
    $0 == event { on = 1; next }
    on && (/^  [a-z_]+:/ || /^[^ #]/) { exit }
    on && /^    paths:/ { paths = 1; next }
    on && paths && /^      - / { sub(/^      - /, ""); print; next }
    on && paths && /^    [a-z]/ { paths = 0 }' "$1" |
    while IFS= read -r pattern; do
      pattern=${pattern//\"/}
      printf '%s\n' "${pattern//\'/}"
    done
}

# A GitHub filter pattern as an extended regex: ** crosses directories
# (**/ also matches none), * and ? do not.
glob_to_regex() { # pattern
  local glob=$1 re="" c i
  for ((i = 0; i < ${#glob}; i++)); do
    c=${glob:i:1}
    if [[ ${glob:i:3} == "**/" ]]; then
      re+="(.*/)?" i=$((i + 2))
    elif [[ ${glob:i:2} == "**" ]]; then
      re+=".*" i=$((i + 1))
    else
      case $c in
        "*") re+="[^/]*" ;;
        "?") re+="[^/]" ;;
        [.+^\$\(\)\|\{\}]) re+="\\$c" ;;
        *) re+=$c ;;
      esac
    fi
  done
  printf '^%s$' "$re"
}

# Would a push that changes these files start the workflow? GitHub applies the
# path filters in order, a later "!" pattern excluding what an earlier one
# included, and runs the workflow if any changed file stays included.
push_triggers() { # workflow changed-file...
  local workflow=$1 file pattern included
  local -a patterns
  shift
  mapfile -t patterns < <(event_paths "$workflow" push)
  ((${#patterns[@]})) || fail "$(basename "$workflow") has no push path filters"
  for file in "$@"; do
    included=0
    for pattern in "${patterns[@]}"; do
      if [[ $pattern == "!"* ]]; then
        [[ ! $file =~ $(glob_to_regex "${pattern#!}") ]] || included=0
      else
        [[ ! $file =~ $(glob_to_regex "$pattern") ]] || included=1
      fi
    done
    ((included == 0)) || return 0
  done
  return 1
}

# Docs, tests, examples, scripts and the bootstrap stack never reach the
# apply, so a push that changes only them must not start a production apply.
test_deploy_applies_only_for_infrastructure_changes() {
  local deploy f
  deploy=$(workflow_files | tail -n 1) || exit 1
  for f in terraform/README.md terraform/docs/ci-cd.md terraform/tests/karpenter.tftest.hcl \
    terraform/charts/karpenter-nodepools/tests/nodepool_test.yaml terraform/examples/x86-deployment.yaml \
    terraform/scripts/teardown.sh terraform/bootstrap/github_oidc.tf terraform/Makefile \
    .github/workflows/ci.yml; do
    if push_triggers "$deploy" "$f"; then fail "a push that changes only $f must not trigger an apply"; fi
  done
  for f in terraform/karpenter.tf terraform/.terraform.lock.hcl terraform/charts/karpenter-nodepools/values.yaml \
    terraform/charts/karpenter-nodepools/templates/nodepool.yaml .github/workflows/deploy.yml; do
    push_triggers "$deploy" "$f" || fail "a push that changes $f must trigger an apply"
  done
  push_triggers "$deploy" terraform/docs/operations.md terraform/eks.tf ||
    fail "a push that changes docs and Terraform must trigger an apply"
}

# docs/ci-cd.md (step 6) moves terraform/.github to the repository root; the
# workflow tests must pass in both places.
test_workflow_tests_pass_before_and_after_activation() {
  command -v git >/dev/null 2>&1 || skip "git is not installed"
  local repo="$TEST_TMP/repo" out="$TEST_TMP/out" name names=()
  for name in $ALL_TESTS; do
    [[ test_$name != "${FUNCNAME[0]}" ]] || continue
    if grep -q workflow_files <<<"$(declare -f "test_$name")"; then names+=("$name"); fi
  done
  ((${#names[@]})) || fail "no workflow tests found"
  mkdir -p "$repo/terraform/scripts/tests" "$repo/terraform/.github"
  cp "$SCRIPTS/tests/run.sh" "$repo/terraform/scripts/tests/run.sh"
  cp -R "$WORKFLOWS" "$repo/terraform/.github/workflows"
  (cd "$repo" && git init -q) || fail "git init failed"
  bash "$repo/terraform/scripts/tests/run.sh" "${names[@]}" >"$out" 2>&1 ||
    { show "$out"; fail "workflow tests failed with the workflows in terraform/.github/workflows/"; }
  mv "$repo/terraform/.github" "$repo/.github"
  bash "$repo/terraform/scripts/tests/run.sh" "${names[@]}" >"$out" 2>&1 ||
    { show "$out"; fail "workflow tests failed after moving the workflows to the repository root"; }
}

test_no_static_aws_keys() {
  local files f key
  files=$(workflow_files) || exit 1
  for f in $files; do
    for key in aws-access-key-id aws-secret-access-key AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY secrets.AWS; do
      assert_not_contains "$f" "$key"
    done
  done
  assert_contains "$WORKFLOWS/deploy.yml" "id-token: write"
  assert_contains "$WORKFLOWS/deploy.yml" "role-to-assume:"
}

# --- runner -------------------------------------------------------------------

ALL_TESTS=$(declare -F | awk '$3 ~ /^test_/ { sub(/^test_/, "", $3); print $3 }')
SELECTED=${*:-$ALL_TESTS}
passed=0 failed=0 skipped=0

for name in $SELECTED; do
  if ! declare -F "test_$name" >/dev/null; then
    printf 'unknown test: %s\n' "$name" >&2
    exit 2
  fi
  TEST_TMP="$TMP_ROOT/$name"
  mkdir -p "$TEST_TMP"
  status=0
  ("test_$name") >"$TEST_TMP/result" 2>&1 || status=$?
  case $status in
    0) printf 'ok    %s\n' "$name"; passed=$((passed + 1)) ;;
    77) printf 'skip  %s\n' "$name"; cat "$TEST_TMP/result"; skipped=$((skipped + 1)) ;;
    *) printf 'FAIL  %s\n' "$name"; cat "$TEST_TMP/result"; failed=$((failed + 1)) ;;
  esac
done

printf '\n%d passed, %d failed, %d skipped\n' "$passed" "$failed" "$skipped"
((failed == 0))
