# Local testing

Every check runs without an AWS account and without credentials. Run them from
`terraform/`.

| Command              | Runs                                                                                                                             | Needs                           |
| -------------------- | -------------------------------------------------------------------------------------------------------------------------------- | ------------------------------- |
| `make tool-versions` | compares the local Terraform, tflint and Helm with the versions in `ci.yml`                                                      | terraform, tflint, helm         |
| `make test`          | `terraform test` for the root and bootstrap stacks, `helm lint --strict`, helm-unittest, `scripts/tests/run.sh`                  | terraform, helm, Docker, jq     |
| `make lint`          | tflint with the AWS ruleset (root, bootstrap and the registry modules), shellcheck, actionlint                                   | terraform, tflint, Docker       |
| `make validate`      | `terraform validate` for both stacks (after `init -backend=false`)                                                               | terraform                       |
| `make fmt-check`     | `terraform fmt -check -recursive`                                                                                                | terraform                       |
| `make validate-k8s`  | `scripts/validate-manifests.sh`: the example images, then the node-pool chart and `examples/` against the Karpenter CRDs on kind | Docker, kind, kubectl, helm, jq |
| `make security`      | checkov on Terraform and the rendered manifests (`make render`), gitleaks on the git history                                     | helm, Docker, git               |
| `make ci`            | `make tool-versions`, then all of the above, one after another: every CI check                                                   | everything above                |

You also need GNU make, bash and jq. `make ci` runs the checks CI runs, with the versions CI
runs:

- **Required locally, the versions in `ci.yml`**: Terraform 1.17.3, tflint v0.66.0 and Helm
  v4.3.3. `make ci` starts with `make tool-versions`, which reads them from `ci.yml`'s env
  (`TERRAFORM_VERSION`, `TFLINT_VERSION`, `HELM_VERSION`) and stops on any difference.
  tflint installs `tflint-ruleset-aws` 0.50.0, pinned in `.tflint.hcl`.
- **Run in containers, with `ci.yml`'s images**: checkov (`bridgecrew/checkov:3.4.14`),
  helm-unittest (`helmunittest/helm-unittest:4.3.0-1.3.0`), shellcheck
  (`koalaman/shellcheck:v0.12.0`), actionlint (`rhysd/actionlint:1.7.12`) and gitleaks
  (`zricethezav/gitleaks:v8.30.1`). The Makefile's defaults are `docker run` commands with
  these images, and a script test fails if they differ from `ci.yml`.
- **On the host for `make validate-k8s`**: kind v0.33.0 (CI's `KIND_VERSION`), kubectl and
  Docker.

A mismatch names the tool, both versions and where CI sets it, then stops `make ci`:

```text
$ make tool-versions
error: terraform 1.10.1 found, CI uses 1.17.3 (TERRAFORM_VERSION in ci.yml)
ok: tflint 0.66.0
error: helm 4.3.0 found, CI uses 4.3.3 (HELM_VERSION in ci.yml)
Install the versions CI uses, or point the Make variables at containers, e.g.
  make ci TERRAFORM='docker run --rm -v "$(CURDIR):$(CURDIR)" -w "$(CURDIR)" hashicorp/terraform:<version>'
(docs/local-testing.md, "Running tools in Docker").
```

## What each layer proves

**`terraform test` (mocked AWS and Helm providers).** It runs real Terraform plans and
applies of the root stack, the registry modules included, against mock providers. Mocked
data sources return realistic values such as AZ names and IDs, partition and account. The
tests check the configuration, not AWS behaviour. They assert on module outputs and on the
decoded values of each Helm release, not on locals, so a value that is computed but never
passed on fails a test:

- the subnet CIDRs, the AZ-ID exclusion, and the clear error for too few AZs;
- the discovery tags, and one NAT gateway by default or one per AZ on request;
- EKS 1.37 and KMS-encrypted Secrets;
- the system node group's taint, label, capacity type and encrypted volumes, and its
  Bottlerocket release read from the SSM parameter of `bottlerocket_version`, not the latest;
- network policy enabled, and add-ons installed before compute, at the EKS default version
  unless `addon_versions` pins a build;
- access entries, with the read-only entry scoped to `kube-system`;
- that the interruption queue and `AWS_REGION` reach the controller, the chart versions
  are pinned, and `skip_crds` is set;
- both architectures and both capacity types, the taint on the graviton pool (and none on
  x86), the CPU and memory limits, the chart checksum on the node-pool release, and the Pod
  Identity binding;
- the variable validations.

The bootstrap tests check that OIDC is opt-in, the trust-policy subjects with GitHub's
default claims and with the ref added (`github_oidc_sub_includes_ref`): the plan role trusts
exactly pull requests and jobs on `main`, each subject exact unless it needs a wildcard, and
the apply role's trust policy is exactly one statement for the `production` environment.
They cover the immutable `owner@<id>/repo@<id>` subject form with and without the ref, an
existing OIDC provider being reused, that the plan
role only reads the state and cannot read other buckets' objects or data (DynamoDB items,
log events, Lambda code, secret values, non-public SSM parameters), the bucket hardening, and
the `backend.hcl` content, including `use_lockfile` and `kms_key_id`.

**helm-unittest.** It renders the node-pool chart and asserts the result: the pinned AMI
alias, IMDSv2 with hop limit 1, encrypted gp3 volumes, the discovery selectors, failure
when a required value is missing, the two pools with their architectures and capacity
types, x86 outweighing Graviton, the taint on the graviton pool only, the generation filter,
requirement values as strings, budgets, consolidation, expiry, `terminationGracePeriod`, and
CPU and memory limits. It also checks that `values.schema.json` rejects unknown keys, wrong
types, unknown architectures and malformed taints.

**kind validation (`make validate-k8s`).** First, every `image:` in `examples/` must be
pinned by `@sha256:` digest and that digest must be an image index with `linux/amd64` and
`linux/arm64` ([`scripts/check-images.sh`](../scripts/check-images.sh), which reads the
registry with `docker buildx imagetools inspect --raw`); an amd64-only image would
crash-loop on the Graviton pool. Then a throwaway kind cluster (Kubernetes 1.37,
pinned by digest) installs the real `karpenter-crd` chart, at `karpenter_version` from
`variables.tf` (1.15.4), and the chart is rendered with `bottlerocket_version` from the same
file; `KARPENTER_VERSION` and `BOTTLEROCKET_VERSION` override them, and
`scripts/validate-manifests.sh --versions` prints what it will use. The rendered node-pool
chart and `examples/` (Deployments and their PodDisruptionBudgets) then go through
`kubectl apply --dry-run=server --validate=strict`.
The API server checks them against the CRDs' OpenAPI schemas and CEL rules, and enforces Pod
Security `restricted` on the demo namespace; warnings count as failures. A self-test runs
first. It applies two invalid NodePools, one breaking the schema and one breaking a CEL
rule, and requires both to be rejected for the expected reason, which proves the validation
is real. The script never touches your kubeconfig. It reuses a cluster named
`KIND_CLUSTER_NAME` if one exists, and `KEEP_CLUSTER=1` keeps a cluster it created.

```bash
bash scripts/validate-manifests.sh --self-test   # only the self-test
KEEP_CLUSTER=1 make validate-k8s                 # keep the kind cluster for repeated runs
```

**Script tests (`scripts/tests/run.sh`).** The operational scripts run against stub
`terraform`, `kubectl`, `aws` and `docker` binaries that log their calls, and `make -n`
prints the Makefile recipes without running them. The tests assert:

- teardown order: workloads, then NodePools, then waiting for NodeClaims, then
  `terraform destroy`;
- teardown never destroys while NodeClaims remain; it skips the Kubernetes steps when
  Terraform state has no cluster or EKS no longer has it, and stops on any other
  `describe-cluster` error;
- the Spot service-linked role script checks before it creates, tolerates "already exists",
  and fails on unexpected errors;
- `verify.sh` checks the controller rollout, then the EC2NodeClasses, then the NodePools;
  on a failure it prints their status conditions, exits non-zero and skips the later checks;
- the plan fingerprint ignores no-op entries, data source reads and JSON key order, changes
  with any planned value, action, unknown value or address, and fails rather than print a
  fingerprint for a plan it cannot read;
- the image check accepts a digest-pinned amd64 and arm64 index, and rejects an
  amd64-only index, a single-platform manifest and a tag without a digest (stubbed
  registry); `validate-manifests.sh` runs it before it creates a kind cluster;
- `variables.tf` is the one source of the pinned versions: `validate-manifests.sh` reads its
  defaults from it (environment overrides win), and `ci.yml`, the Makefile, the chart's
  `appVersion`, the kind node image's Kubernetes minor and the Terraform tests agree with
  it; `ci.yml` and `deploy.yml` pin the same Terraform;
- the Makefile's container images equal `ci.yml`'s, `make tool-versions` reports every
  mismatch with CI's version, and `make ci` checks the versions first and runs actionlint;
- `make up` (init, apply, kubeconfig, verify) and `make bootstrap` run their steps in order;
- the workflows pin actions by SHA, default to a read-only token, use no static AWS keys,
  plan without the state lock, apply in the `production` environment, serialize applies,
  skip the apply for pushes that change only docs, tests, examples or scripts (the push path
  filters, evaluated the way GitHub applies them), and never fail CI on the SARIF upload;
- deploy plans the push to `main` and writes the plan to the job summary; the apply job
  needs that plan, runs only when it has changes, compares fingerprints, applies the saved
  `tfplan` (never `-auto-approve`), and runs `verify.sh` after the apply;
- the workflow tests pass with the workflows in `terraform/.github/workflows/` and, after
  activation, in `.github/workflows/` at the repository root (a copy in a temporary
  repository is checked in both layouts).

Pass test names to run a subset, e.g. `bash scripts/tests/run.sh teardown_order spot_slr_checks_before_create`.

**Scanners.**

- tflint catches provider-level mistakes, such as invalid instance types or deprecated
  arguments, inside the modules too (`call_module_type = "all"`).
- checkov covers Terraform and Kubernetes security misconfigurations. It also downloads
  the registry modules and scans the resources they create. Each suppression carries its
  reason: inline next to the resource (`#checkov:skip=<ID>:<reason>` in `.tf` files,
  `checkov.io/skip<n>` annotations in manifests), or in `.checkov.yaml` for the one
  repository-wide skip.
- gitleaks finds secrets anywhere in the git history.
- actionlint (`make lint`) type-checks the workflows, including expressions and the
  scripts inside `run:` steps.

## Running tools in Docker

The scanners and helm-unittest already run in Docker: the Makefile's defaults for
`CHECKOV`, `GITLEAKS`, `SHELLCHECK`, `ACTIONLINT` and `HELM_UNITTEST` are `docker run`
commands with `ci.yml`'s images (the `*_IMAGE` variables). gitleaks and actionlint mount the
repository root, gitleaks to read the git history; checkov mounts `terraform/` and writes the
registry modules it downloads to `.external_modules/` there. Each is a Make variable, so a
local binary works too, e.g. `make lint SHELLCHECK=shellcheck`.

Terraform, tflint and Helm run from the host and must be CI's versions (`make tool-versions`).
Instead of installing those versions, point the variables at containers. Mount the directory
at the same path inside the container (`$(CURDIR)` is expanded by make), because the
Makefile passes some absolute paths:

```bash
DOCKER_RUN='docker run --rm -v "$(CURDIR):$(CURDIR)" -w "$(CURDIR)"'

make lint \
  TERRAFORM="$DOCKER_RUN hashicorp/terraform:1.17.3" \
  TFLINT="$DOCKER_RUN -v tflint-plugins:/root/.tflint.d --entrypoint tflint ghcr.io/terraform-linters/tflint:v0.66.0"

make test TERRAFORM="$DOCKER_RUN hashicorp/terraform:1.17.3"

# With the helm-unittest plugin installed locally instead of Docker:
make test HELM_UNITTEST="helm unittest"
```

The named volume `tflint-plugins` keeps the AWS ruleset that `tflint --init` downloads,
because each `docker run --rm` starts from a clean container. tflint also evaluates the
registry modules (`call_module_type = "all"`), and those must be downloaded first, so
`make lint` runs `terraform init -backend=false` for both stacks before tflint.

The equivalent one-off commands, which are also what CI runs:

```bash
docker run --rm -v "$PWD:/apps" helmunittest/helm-unittest:4.3.0-1.3.0 charts/karpenter-nodepools
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:v0.12.0 scripts/*.sh scripts/tests/*.sh
make render && docker run --rm -v "$PWD:/tf" -w /tf bridgecrew/checkov:3.4.14 --config-file .checkov.yaml
(cd .. && docker run --rm -v "$PWD:/repo" -w /repo rhysd/actionlint:1.7.12 terraform/.github/workflows/*.yml)   # .github/workflows/*.yml once activated
(cd .. && docker run --rm -v "$PWD:/repo" zricethezav/gitleaks:v8.30.1 git --no-banner --redact /repo)
```

kind cannot run inside a container this way. `make validate-k8s` needs kind, kubectl and
helm on the host, and Docker running.
