# Design decisions

Each decision below comes with its reason. Choices made only for the POC are marked as
trade-offs. [production-path.md](production-path.md) describes what replaces them in
production.

## Structure and tooling

**One root stack and a small bootstrap stack.** [`bootstrap/`](../bootstrap/) creates the
state bucket once, on local state, because a bucket cannot hold the state of its own
creation. It also writes `backend.hcl`. The root stack creates the VPC, EKS, Karpenter and
the node pools in a single `apply`. Splitting into layered stacks (network, cluster,
platform), or using Terragrunt, would mean three ordered applies, glue between them through
remote state, and one more tool for the reviewer. That is more surface to get wrong, for no
benefit at this size. The split belongs to the production path, where the layers have
different owners and change rates.

**Official community modules.** `terraform-aws-modules/vpc` 6.9.0 and
`terraform-aws-modules/eks` 21.30.2 (including its `karpenter` submodule) are pinned to
exact versions. The root stack follows the upstream `examples/karpenter` pattern. These
modules are the most widely run EKS code in Terraform, and Opsfleet engineers know them.
Hand-written resources would mean far more code and more ways to fail on a first apply that
nobody could test beforehand.

**Versions.** EKS 1.37 is the newest version in standard support. Karpenter 1.15.4 is the
release line that supports Kubernetes 1.37, and both its charts (`karpenter-crd` and
`karpenter`) are pinned through `karpenter_version`. Provider constraints are `~> 6.75`
(AWS) and `~> 3.3` (Helm), and Terraform must be `~> 1.17`. The `.terraform.lock.hcl` files
of both stacks are committed with hashes for Linux, macOS (Intel and ARM) and Windows. As a
result, every machine and CI resolves the same provider builds.

**Region and AZs.** The default region is `us-east-1`, which has the widest Graviton and
Spot capacity. AZs are chosen by **zone ID**, not name, because names map to different
physical zones in each account. `use1-az3` is excluded by default because EKS cannot place
control-plane ENIs there. If too few eligible AZs remain, `terraform_data.az_guard` stops
the plan with a message that names the region and the excluded IDs. Without it, the plan
would fail later with a confusing error or silently reuse zones. `name` is limited to 20
characters because the EKS module derives IAM `name_prefix` values from it, and AWS caps
those at 38.

## Network

**Subnet layout.** The private subnets are `/19` per AZ, because the VPC CNI gives every
pod a VPC address and the private subnets hold both nodes and pods. The public subnets are
`/24`, for the NAT gateway and future load balancers. The intra subnets are `/24`, with no
internet route, for the control-plane ENIs. Private subnets carry the tags
`kubernetes.io/role/internal-elb` and `karpenter.sh/discovery`, and public subnets carry
`kubernetes.io/role/elb`. An S3 gateway endpoint (free) keeps ECR image layers off the NAT
gateway.

**A single NAT gateway is the one conscious POC trade-off.** One NAT gateway costs about
$33 a month. Three cost about $100, although they also remove the cross-AZ data charges
that a shared gateway causes. The price of the single gateway is a single point of failure:
if that AZ fails, the private subnets in the other AZs lose egress. Set
`one_nat_gateway_per_az = true` to get one NAT gateway per AZ, with each AZ's private
subnets routed through their own. This is the only place where the POC gives up resilience
to save cost. The other POC defaults on this page, the open endpoint and the CI apply role's
`AdministratorAccess`, give up some security for convenience. Each is one variable or one
policy away from its production setting.

**Public API endpoint, open by default.** The endpoint is public and private. Nodes use the
private endpoint, and people and Terraform use the public one.
`cluster_endpoint_public_access_cidrs` defaults to `0.0.0.0/0`, so the quick start works
from any network without edits. Access still requires IAM authentication and an access
entry. For anything long-lived, restrict it, for example
`cluster_endpoint_public_access_cidrs = ["203.0.113.10/32"]`. Whatever runs Terraform must
still reach the endpoint, because the Helm provider talks to it. GitHub-hosted runners use
wide, changing IP ranges, so a restricted endpoint needs self-hosted runners inside the VPC,
or a fully private endpoint reached over VPN. The checkov finding for the open endpoint is
suppressed, and the reason is written down with the suppression.

## Cluster

**Access entries, API mode only.** `authentication_mode = "API"`, so there is no
`aws-auth` ConfigMap. The quick start grants cluster-admin to whoever applies
(`enable_cluster_creator_admin_permissions = true`), which is the simplest path for one
human. CI turns that off and lists principals explicitly: `cluster_admin_principal_arns`
get `AmazonEKSClusterAdminPolicy`, and `cluster_readonly_principal_arns` get
`AmazonEKSAdminViewPolicy` scoped to the `kube-system` namespace. The read-only role gets
AdminView rather than View because AdminView includes Secrets, and the Helm provider reads
release state from Secrets when it refreshes during `plan`. All three Helm releases live in
`kube-system`, so the namespace scope is enough for `plan`, and the read-only principals
(the CI plan role) cannot read Secrets anywhere else. Explicit entries keep the admin entry
from moving between identities on every apply. A variable validation also refuses a
principal in both lists.

**EKS Pod Identity, not IRSA.** `enable_irsa = false`, so no IAM OIDC provider is created
for the cluster. The Karpenter module creates a Pod Identity association for
`kube-system/karpenter`. The namespace and ServiceAccount come from shared locals, so the
association and the chart cannot drift apart. Pod Identity needs no per-cluster trust policy
edits, and a role can serve several clusters. The controller role's Pod Identity trust guards
against the confused-deputy problem: it accepts only this cluster (an `aws:SourceArn`
condition, which Pod Identity documents). The node role's EC2 trust has no condition, as in
the EKS node IAM role documentation. AWS does not document EC2 sending `aws:SourceAccount`
when it assumes an instance role, and a condition that EC2 does not meet would leave every
Karpenter node without credentials. The `eks-pod-identity-agent` add-on and
`vpc-cni` are installed with `before_compute = true`, before any node joins. The VPC CNI
itself keeps the upstream default and uses `AmazonEKS_CNI_Policy` on the node roles. Moving
it to Pod Identity is a hardening step in the production path.

**Add-ons at the EKS default version, not the newest.** Each managed add-on sets
`most_recent = false`. The module then installs the version that EKS marks as the default
for the cluster's Kubernetes version (its `aws_eks_addon_version` lookup) instead of the
newest build. With the module default, `most_recent = true`, any apply after AWS publishes a
build would upgrade the add-on, even an apply for an unrelated change. AWS sets the default
per Kubernetes version, so add-ons move with a Kubernetes upgrade. Where even that is too
loose, `addon_versions` pins exact builds, for example
`addon_versions = { coredns = "v1.13.2-eksbuild.1" }`.

**System node group: Graviton, on-demand, tainted.** Two `m7g.large` Bottlerocket nodes
(`BOTTLEROCKET_ARM_64`), on-demand, labelled `karpenter.sh/controller=true` and tainted
`CriticalAddonsOnly=true:NoSchedule`. Karpenter must not run on nodes it manages. If it
did, consolidation or a Spot interruption could remove the node running the controller, and
then nobody would be left to launch the replacement. The node group is therefore managed by
EKS and runs on-demand, with no Spot. The taint keeps application pods off these nodes, so
every workload goes through Karpenter. CoreDNS and the add-on DaemonSets tolerate the taint.
Graviton is used here because it is the cheaper option, and all system components ship
arm64 images. `system_node_count` is at least 2 because the chart requires the two
controller replicas on different hosts and spreads them across zones.
`max_size = count + 1` leaves room for rolling node group updates.

**Karpenter controller.** It runs in `kube-system` with two replicas (leader election, one
per system node), pinned to the system nodes through `nodeSelector` and the toleration. It
uses `dnsPolicy: Default`, so it resolves names through the VPC resolver and never waits
for CoreDNS. Requests are 1 CPU and 1 GiB, with a memory limit equal to the request and no
CPU limit. That sizing comes from the Karpenter getting-started guide. `interruptionQueue`
is set to the module's queue.

## Node pools

**Two NodePools: the weight picks the pool, a taint guarantees the default.** `x86` (amd64,
weight 50) and `graviton` (arm64, weight 10, tainted `arch=arm64:NoSchedule`) share one
`EC2NodeClass`. An amd64-only image on arm64 crash-loops with `exec format error`, and a
safe default is better than a cheap surprise, so x86 is the default. The weight only decides
which pool provides *new* nodes: for a pending pod that fits both pools, Karpenter launches
x86. It does not stop kube-scheduler from placing such a pod on an existing Graviton node
with free room, or consolidation from moving it there. The taint does: only pods that
tolerate it run on Graviton. Graviton is opt-in with a `kubernetes.io/arch: arm64` selector
plus the toleration, or preferred with node affinity plus the toleration. Karpenter respects
preferred affinities: it tries the preferred arm64 nodes first and relaxes to x86 only when
it cannot launch them. Multi-arch images remain the recommendation, because they run on
either pool and can use the cheaper Graviton capacity. The taint key `arch` is deliberately
not under `kubernetes.io/`, which is reserved for Kubernetes components. The DaemonSets that
must run on every node tolerate every taint (`operator: Exists`): `aws-node` (VPC CNI) and
`eks-pod-identity-agent` in their upstream charts, and EKS's `kube-proxy` as observed on EKS
clusters (it has no public manifest; check with
`kubectl -n kube-system get ds kube-proxy -o jsonpath='{.spec.template.spec.tolerations}'`).
Any other DaemonSet meant for every node, such as a log agent, needs a toleration for the
taint too, or it never runs on Graviton nodes.

**Spot first, on-demand fallback, wide instance diversity.** Both pools allow
`karpenter.sh/capacity-type` values `spot` and `on-demand`. When both are allowed,
Karpenter launches Spot (with the price-capacity-optimized allocation strategy) and uses
on-demand only when no Spot capacity fits. The requirements allow c, m and r instances of
generation 6 or later with 2, 4, 8 or 16 vCPUs, which is dozens of instance types per
architecture across 3 AZs. Many Spot pools make interruptions and capacity errors rare, and
they leave Karpenter room to pick the cheapest type. A workload that must not run on Spot
pins `karpenter.sh/capacity-type: on-demand`.

**Interruption handling.** The Karpenter module creates an SQS queue (SSE on) and
EventBridge rules for Spot interruption warnings, rebalance recommendations, instance state
changes, scheduled AWS Health events and capacity-reservation interruptions. Karpenter
consumes the queue and acts on Spot interruption warnings, scheduled maintenance events and
instances stopping or terminating. On a two-minute Spot warning it cordons and drains the
node and launches a replacement right away, instead of losing the pods when the instance
disappears. Rebalance recommendations reach the queue too, but Karpenter only records them
as events; it does not drain a node on them.

**Consolidation, budgets, expiry, limits.** The pools use
`consolidationPolicy: WhenEmptyOrUnderutilized` with `consolidateAfter: 1m`, so empty or
underused nodes go quickly. The disruption budget is `nodes: "10%"`, so consolidation and
drift, the voluntary disruptions, never replace more than a tenth of a pool at once.
`expireAfter: 720h` replaces every node within 30 days, so no node runs for months. Expiry
is forceful: the budget does not hold it back, so Karpenter starts draining a node as soon
as it expires, and nodes launched together expire together. The control on expiry is the
PodDisruptionBudget, which the drain respects, so workloads need PDBs. The example PDBs set
`unhealthyPodEvictionPolicy: AlwaysAllow` (stable since Kubernetes 1.31): pods that are not
Ready, such as a crash-looping replica, can always be evicted, so they never block a drain.
`terminationGracePeriod: 24h` is the backstop, not the mechanism. It caps how long a
draining node waits for pods that still block eviction (a PDB that never allows it,
`karpenter.sh/do-not-disrupt`) and then deletes them, so expiry and drift cannot stall
indefinitely.
`limits.cpu` (from `nodepool_cpu_limit`, default 100 vCPUs per pool) and `limits.memory`
(from `nodepool_memory_limit`, default `400Gi` per pool) stop a runaway Deployment from
becoming a runaway bill. The memory limit also covers memory-heavy instance types, which
reach a CPU limit late.

**Bottlerocket, pinned AMI alias, drift.** The `EC2NodeClass` uses
`bottlerocket@v1.71.0` (`bottlerocket_version`), not `@latest`. Bottlerocket is a minimal,
immutable, container-only OS with a read-only root filesystem and SELinux enforcing. Pinning
it makes node images change only through a reviewed Terraform change. Bumping the version
marks every node as drifted, and Karpenter replaces the nodes gradually, within the 10%
budget. That gives a controlled rolling AMI upgrade instead of whatever `latest` resolves to
on a given day. The pinned release must ship the `aws-k8s-<version>` variant for the
cluster's Kubernetes version, so a Kubernetes upgrade starts with a Bottlerocket bump (see
[operations.md](operations.md#upgrading-kubernetes)). The system node group runs the same
release. Its AMI release version comes from the public SSM parameter that Bottlerocket
publishes for each release, `/aws/service/bottlerocket/aws-k8s-<version>/arm64/<release>/image_version`
(a value such as `1.71.0-<commit>`, the form managed node groups accept). The module default,
`use_latest_ami_release_version`, reads the latest release on every plan instead, so any
apply after a new Bottlerocket release would roll the system nodes. With the pin, bumping
`bottlerocket_version` rolls them once, through the managed node group's rolling update. A
release without the cluster's variant fails the plan at that lookup, before anything
changes, instead of leaving the `EC2NodeClass` unable to resolve its alias.

**IMDSv2 with hop limit 1.** `httpTokens: required` and `httpPutResponseHopLimit: 1` on
Karpenter nodes. The EKS module applies the same default to the system node group. Pods sit
one network hop behind the node, so they cannot reach the instance metadata service and
cannot borrow the node role's credentials. Workloads that need AWS access get it through
Pod Identity. For the same reason the Karpenter controller cannot discover its region from
instance metadata, so the chart values set `AWS_REGION` (from `var.region`) in its
environment.

## Security and operations

**Encryption.**
- Kubernetes Secrets: envelope encryption with a KMS key created by the EKS module, with
  key rotation on. Its key administrators are `cluster_admin_principal_arns`, or the
  identity running Terraform when that list is empty. With the module default, whoever
  applied last would become the only key administrator, so the key policy would change
  between a human's apply and CI's.
- Node volumes: `gp3` with `encrypted: true`, both on Karpenter nodes (`EC2NodeClass`) and
  on the system node group (explicit Bottlerocket OS and data volumes in its launch
  template).
- Interruption queue: SQS managed SSE.
- State bucket: a dedicated KMS key with rotation, an S3 bucket key, versioning, all public
  access blocked, `BucketOwnerEnforced`, and a policy that denies non-TLS requests and TLS
  versions older than 1.2.

The rendered `backend.hcl` sets `kms_key_id`. With only `encrypt = true`, the S3 backend
would send an explicit SSE-S3 header and bypass the key.

**Logs.** The control plane sends `api`, `audit` and `authenticator` logs to CloudWatch, and
the VPC sends flow logs to CloudWatch. Both keep `log_retention_days` (default 30). That
covers who did what in the cluster and what talked to what in the VPC, without paying for
indefinite retention.

**Network policy enforced.** The VPC CNI add-on runs with `enableNetworkPolicy = "true"`
(the eBPF network policy agent). Without it, NetworkPolicy objects are accepted but silently
ignored. The demo namespace ships a default-deny policy, together with Pod Security
`restricted`, as a reference for a hardened workload.

**Node pools as a local Helm chart, not `kubernetes_manifest`.**
`kubernetes_manifest` needs the CRD schemas at plan time. On a fresh account the cluster and
the CRDs do not exist yet, so the first plan fails. The local chart
[`charts/karpenter-nodepools`](../charts/karpenter-nodepools/) is installed by a
`helm_release`, which needs nothing at plan time. It can be linted, unit-tested with
helm-unittest, and validated against the real CRDs on kind. Its `values.yaml` is the
contract with `local.nodepool_values` in `karpenter.tf`, and `values.schema.json` enforces
that contract: Helm rejects unknown keys, wrong types and unsupported architectures, so a
misspelt value fails `helm lint`, the unit tests and the release instead of being silently
ignored.

**Chart edits roll out by themselves.** The Helm provider decides whether to upgrade a
release from the chart version and the values, not from the rendered templates. Terraform
therefore hashes the chart's files (its unit tests excepted) and passes the hash as the
`chartChecksum` value, which the chart renders as an annotation on each NodePool. Any edit
to the chart changes the values, so the next apply upgrades the release without a
`Chart.yaml` version bump. The annotation sits on the NodePool's metadata, not on its node
template, so a chart edit alone does not make Karpenter replace nodes.

**CRDs in their own release.** Helm installs a chart's `crds/` directory on first install
and never upgrades it. CRDs therefore come from the `karpenter-crd` chart in its own
`helm_release`, and the `karpenter` release sets `skip_crds = true`. A Karpenter version bump
then upgrades the CRDs as well as the controller.

**Alpha feature gates left off.** `spotToSpotConsolidation`, `nodeRepair`, `nodeOverlay`,
`staticCapacity` and the other alpha gates keep the chart defaults (off). Alpha behaviour
can change between minor releases, and this cluster should behave as the documented
defaults do. Without Spot-to-Spot consolidation, Karpenter still deletes empty or
underused Spot nodes and replaces on-demand nodes with Spot. It does not replace a Spot node
with a cheaper Spot node.

**Spot service-linked role through a script.** EC2 needs `AWSServiceRoleForEC2Spot` to
launch Spot instances. A fresh or API-only account may lack it, and then every Spot launch
fails. The role is account-wide and often exists already, so a Terraform resource would fail
with "already exists" in many accounts. [`scripts/ensure-spot-slr.sh`](../scripts/ensure-spot-slr.sh)
(run by `make bootstrap`) creates it only when it is missing. It tolerates concurrent
creation and fails loudly on any other error. `make down` leaves the role in place for the
same reason.

**GitHub OIDC is opt-in.** By default `bootstrap/` creates only the state bucket. With
`enable_github_oidc = true` it also creates the OIDC provider and two roles. There are two
reasons. First, a reviewer running the quick start must not end up with an
AdministratorAccess role in their own account that trusts the candidate's public
repository. Second, AWS allows one `token.actions.githubusercontent.com` provider per
account, so creating it unconditionally would fail in any account that already uses GitHub
Actions. `github_oidc_provider_arn` reuses an existing provider.

The plan role trusts only `repo:<repo>:pull_request`. Plans run with `-lock=false`, so the
role only reads and decrypts the state. `ReadOnlyAccess` reads data as well as
configuration, so explicit Denies remove the data reads a plan of this stack never needs:
objects in other buckets, DynamoDB items, CloudWatch log events and queries, Lambda code,
Secrets Manager values, and SSM parameters other than AWS's public `/aws/service/` ones.
Anyone with push access can still run code as this role from a pull request branch; what it
can then read is listed in [ci-cd.md](ci-cd.md#what-the-plan-role-exposes). The apply role trusts
`repo:<repo>:environment:production` and has `AdministratorAccess`, a documented POC
trade-off. GitHub's default claim for an environment job names no branch, so the
`production` environment's deployment-branch rule (`main` only) is a mandatory part of the
setup, not an option. With `github_oidc_sub_includes_ref = true`, after the repository's
subject template is set to include the ref, the trust policy itself requires
`refs/heads/main`. `github_repository` also accepts GitHub's immutable
`owner@<id>/repo@<id>` subject form, the default for repositories created after
2026-07-15. See [ci-cd.md](ci-cd.md).

**S3 native locking.** `use_lockfile = true` writes a `.tflock` object next to the state, so
no DynamoDB table is needed. DynamoDB-based locking is deprecated in current Terraform.

**Teardown order.** Karpenter's instances are not in Terraform state. In Terraform, the
node-pool release depends on the controller release, which depends on the whole EKS module,
including the system node group. Destroy therefore removes the node pools first, while the
controller still runs, and removes the node group last. Helm returns as soon as the NodePool
objects are deleted, not when their instances are gone. For that reason
[`scripts/teardown.sh`](../scripts/teardown.sh) deletes the NodePools and waits for every
NodeClaim to disappear before it runs `terraform destroy`. It refuses to destroy after a
timeout rather than orphan instances. It first checks that the cluster still exists, so a
re-run after a partial destroy goes straight to `terraform destroy`. See
[operations.md](operations.md#teardown).

## The honest limit: no real plan or apply was run

This was built without access to an AWS account. No `terraform plan` or `apply` ran against
real infrastructure, so the reviewer's first apply is the first real one. The design leans
on upstream-proven module patterns for that reason. Everything that can be checked without
AWS was checked. See [local-testing.md](local-testing.md) for the commands.

- **`terraform test` with mocked providers**, for the root and bootstrap stacks. The tests
  assert on what the stack actually hands on, module outputs and the decoded Helm values of
  each release, not on locals, so a value that never reaches its resource fails a test. They
  assert EKS 1.37, the subnet CIDRs, the AZ-ID exclusion and the guard for too few AZs, the
  discovery tags, single NAT by default and one per AZ on request, KMS Secrets encryption,
  the system node group's taint, label, capacity type and encrypted volumes, its Bottlerocket
  release taken from the SSM parameter of `bottlerocket_version` rather than the latest,
  network policy on, add-ons before compute and at the EKS default version unless
  `addon_versions` pins a build, and access entries, including the `kube-system` scope of
  the read-only entry. For Karpenter they assert that the interruption queue and `AWS_REGION`
  are wired into the controller, the chart versions are pinned, `skip_crds` is set, both
  architectures and both capacity types are present, the graviton pool is tainted and x86
  is not, the CPU and memory limits follow their variables, and the node-pool release
  carries the chart checksum. They also check the Pod Identity binding, the bootstrap
  bucket's hardening, the native locking in `backend.hcl`, opt-in OIDC, the trust-policy
  subjects in both modes (default claims, and claims with the ref) and the immutable subject
  form, the plan role's read-only state access and its Denies on other buckets' objects and
  on data reads, and the variable validations.
- **helm-unittest** for the node-pool chart: pinned AMI alias, IMDSv2 with hop limit 1,
  encrypted gp3 volumes, discovery selectors, required values, two pools with the right
  architecture and capacity types, x86 outweighing Graviton, the taint on the graviton pool
  only, the generation filter, budgets, consolidation, expiry, `terminationGracePeriod`, CPU
  and memory limits, and `values.schema.json` rejecting unknown keys, wrong types, unknown
  architectures and malformed taints.
- **kind** (Kubernetes 1.37) with the real `karpenter-crd` 1.15.4. The rendered chart and
  `examples/` (Deployments and their PodDisruptionBudgets) pass a server-side dry run with
  strict field validation, which checks the OpenAPI schemas and the CEL rules. A self-test
  first proves that invalid NodePools are rejected, so the validation cannot silently pass.
  Pod Security `restricted` warnings count as failures.
- **Script tests** with stubbed `terraform`, `kubectl` and `aws`. They check the teardown
  order, that teardown never destroys while NodeClaims remain, that it skips the Kubernetes
  steps when the cluster is already gone and stops on any other `describe-cluster` error, the
  idempotency of the Spot service-linked role script, the Makefile's step order, the
  post-apply checks in `verify.sh`, the plan fingerprint, the multi-arch image check, that
  every pinned version agrees with `variables.tf` and the Makefile's images and tools with
  `ci.yml`, and workflow properties: SHA-pinned actions, no static keys, the production
  environment, plans without the state lock, serialized applies, an apply that needs the
  reviewed plan and checks its fingerprint, no apply for docs-only pushes, and a SARIF upload
  that cannot fail CI. The workflow tests pass with the workflows under `terraform/` and at the
  repository root.
- **Scanners**: tflint with the AWS ruleset (including inside the modules), checkov on
  Terraform and on the rendered Kubernetes manifests (every suppression has a written
  reason), gitleaks on the full git history, actionlint and shellcheck.

These checks cannot catch runtime behaviour: IAM permission gaps that AWS reports only at
call time, add-on version resolution for 1.37, the Bottlerocket SSM parameters for 1.37,
Spot capacity in the chosen region, and service quotas. Those surface on the first apply, or
on the first `make demo`.
