# Production path

This POC is one cluster in one account, in one Terraform stack. The list below shows how it
grows into a production platform, roughly in the order the steps pay off. For the full
target architecture (accounts, network, compute, data, security, CI/CD, observability,
cost), see [architecture/README.md](../../architecture/README.md).

## Structure and accounts

- **Layered stacks.** Split the root stack into `network` (VPC, endpoints), `cluster` (EKS,
  system node group, access) and `platform` (Karpenter, add-ons). Each layer gets its own
  state, its own blast radius and its own change rate, and the layers connect through outputs
  or SSM parameters. Terragrunt, or Terraform Stacks, adds DRY inputs and dependency
  ordering once the same layers repeat across environments.
- **Multi-account.** Use AWS Organizations with separate accounts for dev, staging,
  production, shared services (ECR, CI identities) and security (logs, GuardDuty and
  Security Hub administration). Each environment gets its own state bucket and its own CI
  roles. Promotion becomes the same code with different inputs, never a copy.
- **Least-privilege CI, proven rather than assumed.** Replace `AdministratorAccess` on the
  apply role with a policy generated from what the pipeline actually calls: run the apply
  role through a full apply, an upgrade (Kubernetes version, Karpenter, Bottlerocket) and a
  destroy in a sandbox account, then let IAM Access Analyzer generate the policy from that
  CloudTrail activity. Then prove it: attach only the generated policy and repeat the full
  apply, upgrade and destroy, which must all succeed. Two traps decide whether the proof
  means anything:
  - Check every conditioned action against the condition keys the Service Authorization
    Reference lists for it. A condition on a key the action never sends does not narrow
    the Allow, it turns it into a silent deny that only shows when that call is made.
  - A missing List or Describe permission can surface as an empty result rather than
    AccessDenied, for example where a tool reads a failed lookup as "nothing there". So the
    proof checks outcomes (the resources exist, `scripts/verify.sh` passes, the destroy
    leaves nothing behind), not only the absence of errors.

  Add a permissions boundary on every IAM role the stack creates, and replace
  `ReadOnlyAccess` on the plan role with a read policy for the same services. Pin the
  branch in the OIDC trust (`github_oidc_sub_includes_ref`). The apply already applies
  exactly the reviewed plan, checked by fingerprint (see
  [ci-cd.md](ci-cd.md#applying-the-reviewed-plan)); with a private repository or an
  encrypted artifact it could apply the reviewed plan file itself.

## Network

- **NAT gateway per AZ.** Set `one_nat_gateway_per_az = true`. It removes the POC's single
  point of failure for egress.
- **Private API endpoint.** Turn off the public endpoint. Reach the cluster over Client VPN,
  Direct Connect or a bastion with SSM, and run CI on self-hosted runners inside the VPC
  (for example actions-runner-controller on the cluster or a tooling cluster). At the very
  least, restrict `cluster_endpoint_public_access_cidrs`.
- **Interface VPC endpoints.** Add endpoints for ECR (`api`, `dkr`), STS, EKS Auth (Pod
  Identity), Secrets Manager, KMS, SSM and CloudWatch Logs, as in the target architecture.
  Image pulls, Pod Identity credentials and calls to those APIs then stay off the NAT
  gateway, and endpoint policies can limit them to the organization. At low volume they cost
  more than the NAT data processing they save; the control is the reason. The NAT gateway
  stays for everything else. Only if the private subnets must have no NAT at all, add EC2
  and SQS endpoints for Karpenter's calls (and EKS, which it uses to discover the cluster),
  and set Karpenter up for an isolated VPC: IAM has no VPC endpoint, so the node instance
  profile must exist beforehand, and `settings.isolatedVPC` stops it calling the pricing API.

## Cluster and workloads

- **GitOps for in-cluster resources.** Let Terraform stop at the cluster and a bootstrap of
  Argo CD (or Flux). Node pools, the Karpenter release and add-ons become Git-reviewed
  manifests that Argo CD reconciles, with drift detection and no Helm state in Terraform.
  This also removes the Helm provider's dependency on reaching the API during
  `terraform plan`.
- **More managed add-ons.** Install the EBS CSI driver for persistent volumes, the AWS Load
  Balancer Controller for ingress, metrics-server and ExternalDNS. Each runs with a Pod
  Identity role. Move the VPC CNI from the node role to Pod Identity as well, and remove
  `AmazonEKS_CNI_Policy` from the node roles.
- **Karpenter tuning.** Turn on Spot-to-Spot consolidation once it leaves alpha. Add
  dedicated pools where workloads need them (GPU, memory-optimized, on-demand-only for
  stateful services). Pair `limits` with budgets per schedule, for example no consolidation
  or drift during business hours (budgets never hold back expiry or interruptions).
- **Pod Disruption Budgets and topology spread** on every workload, so that consolidation,
  drift and Spot interruptions never take a service below its minimum. Like the examples,
  each budget sets `unhealthyPodEvictionPolicy: AlwaysAllow`, so a crash-looping pod cannot
  block a node drain.
- **Upgrades.** Run the EKS version, add-ons, Karpenter and Bottlerocket on a regular
  cadence, staged through the environments. Bottlerocket bumps already roll out through
  drift within the disruption budget, and come first in a Kubernetes upgrade (see
  [operations.md](operations.md#upgrading-kubernetes)).

## Security and observability

- **Detection and posture.** Enable GuardDuty (with EKS protection and runtime monitoring),
  Security Hub, AWS Config and CloudTrail organization trails, all delivered to the security
  account.
- **Encryption.** Encrypt the node volumes (today: the account's default EBS key) and the
  CloudWatch log groups with customer-managed KMS keys.
- **Admission policy.** Use Kyverno or Gatekeeper to enforce signed images from approved
  registries, resource requests and Pod Security across namespaces.
- **Observability.** Use Prometheus (Amazon Managed Service for Prometheus) and Grafana for
  metrics, including Karpenter's own metrics for provisioning latency, interruptions and
  consolidation. Ship logs with Fluent Bit and traces with ADOT. Alert on pending pods,
  NodeClaim launch failures and interruption queue depth.
- **Cost.** Use cost allocation tags (already applied through `default_tags` and the
  `EC2NodeClass` tags), Kubecost or Split Cost Allocation Data for per-namespace cost, and
  Savings Plans for the steady on-demand baseline.
