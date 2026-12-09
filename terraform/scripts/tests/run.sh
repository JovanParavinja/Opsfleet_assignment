#!/usr/bin/env bash
# Tests for the Makefile, the operational scripts and the CI/CD workflows.
#
# Nothing here touches AWS or a cluster. The scripts run against stub
# `terraform`, `kubectl` and `aws` executables that log their arguments, and/or
# with DRY_RUN=1. Makefile tests only use `make -n` (print, never execute).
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
unset TERRAFORM KUBECTL AWS HELM DRY_RUN MAKEFLAGS MFLAGS MAKELEVEL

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

# --- Makefile (`make -n` prints the commands without running them) -------------

make_n() { # target... : `make -n` output in $TEST_TMP/make.out
  command -v make >/dev/null 2>&1 || skip "make is not installed"
  (cd "$TF_DIR" && make -n "$@") >"$TEST_TMP/make.out" 2>&1 || { show "$TEST_TMP/make.out"; fail "make -n $* failed"; }
}

test_make_up_runs_init_then_apply() {
  make_n up
  assert_order "$TEST_TMP/make.out" \
    "terraform init -input=false -backend-config=backend.hcl" \
    "terraform apply" \
    "aws eks update-kubeconfig"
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
  for target in bootstrap init plan apply up kubeconfig down demo demo-clean \
    fmt fmt-check validate lint test validate-k8s render security ci help; do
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
  local deploy
  deploy=$(workflow_files | tail -n 1) || exit 1
  assert_contains "$deploy" "environment: production"
  assert_contains "$deploy" "terraform apply -auto-approve -input=false"
}

# Plans never take the state lock, so the plan role needs no write access to the
# state bucket; applies keep locking.
test_plan_runs_without_state_lock() {
  local deploy
  deploy=$(workflow_files | tail -n 1) || exit 1
  assert_matches "$deploy" "run: terraform plan -lock=false( |$)"
  assert_not_contains "$deploy" "-lock-timeout=5m"
  assert_matches "$deploy" "run: terraform apply .*-lock-timeout="
  assert_count "$deploy" "-lock=false" 1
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
