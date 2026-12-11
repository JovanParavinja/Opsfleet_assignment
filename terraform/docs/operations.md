# Operations

Running costs, Kubernetes upgrades, releasing a stuck state lock, the teardown in detail,
what a teardown leaves behind, and how to remove the bootstrap stack. Run every command from
`terraform/`.

## Cost

These are rough monthly figures at us-east-1 on-demand prices, for the cluster with no workloads.

| Item                                                     | ~USD / month |
| -------------------------------------------------------- | -----------: |
| EKS control plane                                        |           73 |
| NAT gateway (1) and its public IPv4 address, before data |           37 |
| 2 × `m7g.large` system nodes with their EBS volumes      |          124 |
| KMS keys (EKS Secrets, state bucket)                     |            2 |
| CloudWatch Logs (control plane, flow logs; 30 days)      |         5-20 |
| **Baseline**                                             |     **~250** |

Karpenter nodes cost extra and depend on the workload. The demo adds a few small Spot
instances, typically a few cents per hour each. Consolidation removes them within minutes of
`make demo-clean`.

## Upgrading Kubernetes

Upgrade one minor version at a time. Change the versions in this order, each through a
reviewed apply:

1. `karpenter_version`: a release that supports the new Kubernetes version (see Karpenter's
   compatibility matrix).
2. `bottlerocket_version`: a release that ships the `aws-k8s-<new version>` variant, as well
   as the current one, preferably the newest (see below). Both node types resolve the
   release through the public SSM parameters of the variant that matches the cluster's
   Kubernetes version: Karpenter its `bottlerocket@<version>` alias, the system node group
   its AMI release version. Karpenter's nodes drift to the new release and are replaced
   within the disruption budget. The system node group rolls once, within its update config
   (the module default lets a third of the nodes be unavailable at a time).
3. `kubernetes_version`. If the pinned Bottlerocket release has no variant for the new
   version, the plan fails at the system node group's SSM lookup, before anything changes.
   The apply upgrades the control plane and rolls the system node group to the new version.
   The managed add-ons then move to the default version EKS sets for the new Kubernetes
   version; builds pinned in `addon_versions` must be updated in the same change.
   Karpenter's nodes drift to the AMI of the new variant and are replaced within the
   disruption budget.

**Why the newest Bottlerocket release in step 2.** A Bottlerocket release has the same
release version, `<release>-<commit>`, in every Kubernetes variant, so step 3 does not
change the system node group's `release_version`. The AWS provider then sends EKS
only the new Kubernetes version, and EKS rolls the nodes to its latest Bottlerocket release
for that version. When that is the pinned release, nothing else happens. If a newer release
came out in between, the next plan shows the node group's `release_version` going from that
release back to the pin. Rather than roll the system nodes back, set `bottlerocket_version`
to the release the plan shows as the current value (`1.72.1-<commit>` becomes `v1.72.1`).
The system nodes then stay as they are, and Karpenter's nodes drift to the same release.

## Releasing a stuck state lock

The state uses S3 native locking (`use_lockfile = true`): while Terraform holds the lock,
a `.tflock` object sits next to the state object, and there is no DynamoDB table. An apply
that was cancelled or timed out, in CI or on a workstation, can exit without deleting it.
Every later plan or apply that takes the lock then fails with `Error acquiring the state
lock`, and the error's lock info shows the lock `ID`, `Who` took it and when. In CI only the
apply job takes the lock, for its plan and its apply; the plan job runs with `-lock=false`.
Local plans and applies take it too. To release it:

1. Confirm that nothing still holds it on purpose. No apply run is in progress in the
   repository's Actions tab (or `gh run list --status in_progress`), and the person or host
   in `Who` is not running Terraform. Releasing the lock of a live run lets two writers
   change the state at once.
2. Release it with the ID from the error: `terraform force-unlock <LOCK_ID>` (after
   `make init`). Terraform asks for confirmation and deletes the `.tflock` object.
3. Run a new plan and review it before applying. The cancelled apply may have finished some
   changes; the state records those, and the plan shows what is left.

## Teardown

`make down` runs [`scripts/teardown.sh`](../scripts/teardown.sh). The order matters.
Karpenter's instances are not in Terraform state. A plain `terraform destroy` would remove
the controller while its nodes are still running. The EC2 instances would be orphaned, and
their ENIs would block deleting the subnets and the VPC. The script therefore:

1. Checks that the cluster in Terraform state still exists (`aws eks describe-cluster`).
2. Deletes the demo workloads.
3. Deletes all NodePools, so that Karpenter drains and terminates its nodes.
4. Waits until no NodeClaim is left.
5. Runs `terraform destroy`, which asks for confirmation. For an unattended run, export
   `TF_CLI_ARGS_destroy=-auto-approve`.

kubectl uses a temporary kubeconfig for that cluster, never your current context.
`make down DRY_RUN=1` prints the commands instead of running them.

**How long it can wait.** `kubectl delete nodepools` waits up to `NODECLAIM_TIMEOUT` (900
seconds by default) for the NodePools to go. The script then polls the NodeClaims every
`POLL_INTERVAL` seconds (default 10) for up to another `NODECLAIM_TIMEOUT`. In the worst case
it gives up after about 30 minutes. It never runs `terraform destroy` while NodeClaims remain:
it exits with an error and names them, and you re-run it after checking the controller logs
(`kubectl -n kube-system logs deploy/karpenter`).

**Re-running after a partial destroy.** The script is safe to run again. If Terraform state
no longer has a cluster, or EKS no longer has it (`describe-cluster` returns
`ResourceNotFoundException`), the script skips the kubeconfig, NodePool and NodeClaim steps
and goes straight to `terraform destroy`. Any other `describe-cluster` error, such as
expired credentials or a missing permission, stops the script without destroying anything.
If the cluster disappeared while Karpenter nodes were still running, terminate those first:

```bash
cluster=$(terraform output -raw cluster_name)
aws ec2 describe-instances --region "$(terraform output -raw region)" \
  --filters "Name=tag:kubernetes.io/cluster/$cluster,Values=owned" "Name=tag-key,Values=karpenter.sh/nodepool" \
            "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].InstanceId' --output text
```

Inside Terraform, the node-pool release depends on the controller, and the controller
depends on the system node group, so `destroy` removes them in the safe order as well.

## What `make down` leaves behind

- **The bootstrap stack**: the state bucket, its KMS key and, if you enabled them, the
  GitHub OIDC provider and CI roles. See [Removing the bootstrap stack](#removing-the-bootstrap-stack).
- **The `AWSServiceRoleForEC2Spot` service-linked role**, on purpose. It is account-wide,
  often existed before, and every Spot user in the account needs it, so neither Terraform nor
  the teardown owns it. Delete it only if nothing else in the account launches Spot:
  `aws iam delete-service-linked-role --role-name AWSServiceRoleForEC2Spot`.
- **The EKS Secrets KMS key, pending deletion.** KMS never deletes a key immediately.
  `terraform destroy` schedules the deletion, and the key stays in the *Pending deletion*
  state for the deletion window (30 days, the KMS default), unusable, before AWS deletes
  it. `aws kms list-keys` still lists it in that time. The state bucket's key does the same
  when the bootstrap stack is destroyed.
- **GuardDuty Runtime Monitoring resources, in some accounts.** Managed sandbox and
  landing-zone accounts often have GuardDuty Runtime Monitoring with automated agent
  configuration. GuardDuty then adds an interface VPC endpoint
  (`com.amazonaws.<region>.guardduty-data`) and a security group for it to the VPC. Neither
  is in Terraform state. The AWS provider (6.43 and later) deletes them during
  `terraform destroy`, but a service control policy can deny that, and GuardDuty can create
  them again. Deleting the subnets or the VPC then fails with `DependencyViolation`. Find and
  remove them, then run `make down` again:

  ```bash
  region=$(terraform output -raw region)
  aws ec2 describe-vpc-endpoints --region "$region" \
    --filters "Name=vpc-id,Values=$(terraform output -raw vpc_id)" "Name=service-name,Values=com.amazonaws.$region.guardduty-data" \
    --query 'VpcEndpoints[].{endpoint: VpcEndpointId, securityGroups: Groups[].GroupId}'
  aws ec2 delete-vpc-endpoints --region "$region" --vpc-endpoint-ids <vpce-id>
  aws ec2 delete-security-group --region "$region" --group-id <sg-id>   # after the endpoint is gone
  ```

  If the delete is denied or the endpoint comes back, ask the account owner to turn off
  GuardDuty's automated agent configuration for this account first.

## Removing the bootstrap stack

The bootstrap stack is not part of `make down`. The state bucket has `force_destroy = false`,
so it cannot be deleted while it still holds state versions. To remove it, empty the bucket
with the S3 console's *Empty* action, or with the commands below, and then destroy the stack.
Run it from the machine that ran `make bootstrap`, because the bootstrap stack keeps local
state.

```bash
bucket=$(terraform -chdir=bootstrap output -raw state_bucket_name)
aws s3api delete-objects --bucket "$bucket" --delete "$(aws s3api list-object-versions --bucket "$bucket" \
  --query '{Objects: [Versions, DeleteMarkers][].{Key: Key, VersionId: VersionId}, Quiet: `true`}' --output json)"
terraform -chdir=bootstrap destroy
```

`delete-objects` accepts at most 1,000 versions per call. If the bucket holds more (every
locked plan or apply adds versions of the `.tflock` object), use the console's *Empty*
action instead.
