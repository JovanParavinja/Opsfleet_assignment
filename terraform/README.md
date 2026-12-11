# EKS with Karpenter on Graviton and Spot

Terraform for a proof of concept: a new VPC, an EKS cluster on the latest Kubernetes version,
and Karpenter launching x86 and Graviton (arm64) nodes, Spot first with on-demand fallback.

## What it builds

- **VPC** `10.0.0.0/16`, 3 AZs: private subnets for nodes and pods, public for the NAT gateway
  (one by default), intra for the control-plane ENIs; an S3 gateway endpoint and flow logs.
- **EKS 1.37**: access entries, KMS-encrypted Secrets, control-plane logs, Pod Identity, and
  managed add-ons (VPC CNI with network policy, Pod Identity agent, CoreDNS, kube-proxy).
- **System node group**: 2 × `m7g.large` Graviton, on-demand, Bottlerocket, tainted
  `CriticalAddonsOnly`, for Karpenter and the cluster add-ons only.
- **Karpenter 1.15.4** with a Spot interruption queue, and two Bottlerocket NodePools: `x86`
  (the default) and `graviton` (opt-in, tainted). Both run Spot first with on-demand fallback on c/m/r
  instances of generation 6+, consolidate idle nodes, replace nodes after 30 days, and have
  CPU and memory limits.
- **Remote state** in S3 (KMS, versioning, native locking) from the [`bootstrap/`](bootstrap/)
  stack; tests and scanners that need no AWS account; GitHub Actions for plan and apply.

```mermaid
flowchart LR
    dev(["Developer: terraform, kubectl"])
    state[("S3 state bucket (bootstrap)")]
    eks["EKS 1.37 control plane"]
    eb["EventBridge rules: Spot interruption, instance state change, scheduled health events"]
    sqs[["SQS interruption queue"]]
    subgraph vpc["VPC 10.0.0.0/16, 3 AZs"]
        direction TB
        eni["Intra subnets: control-plane ENIs"]
        subgraph private["Private subnets"]
            direction TB
            system["System node group: 2 x m7g.large, on-demand, taint CriticalAddonsOnly<br/>Karpenter controller x2, CoreDNS"]
            x86["NodePool x86: amd64, weight 50 (default)<br/>Spot first, on-demand fallback"]
            graviton["NodePool graviton: arm64, weight 10, taint arch=arm64 (opt-in)<br/>Spot first, on-demand fallback"]
        end
        nat["Public subnets: NAT gateway (one by default)"]
    end
    dev --> eks
    dev -.-> state
    eks --- eni
    eb --> sqs --> system
    system -- "Karpenter launches, terminates" --> x86
    system -- "Karpenter launches, terminates" --> graviton
```

## Prerequisites

- Terraform >= 1.17, AWS CLI v2 (the Helm provider authenticates with `aws eks get-token`),
  kubectl, GNU make and bash. helm and Docker only for the [local checks](docs/local-testing.md).
- Administrator credentials for a sandbox AWS account. The default region is `us-east-1`.
  The empty cluster costs about $250 a month ([cost breakdown](docs/operations.md#cost)).

## Quick start

```bash
cd terraform
make bootstrap   # once per account: EC2 Spot service-linked role, state bucket, backend.hcl
make up          # terraform init + apply (about 15-20 minutes), the kubeconfig entry, a live check
make demo        # optional: x86, Graviton and multi-arch workloads (see below)
```

`make up` ends with a live check (`make verify`): unless the Karpenter controller is running
and its EC2NodeClass and both NodePools are `Ready`, it fails and prints their status conditions.

To change defaults (region, name, endpoint CIDRs, node-pool limits), copy
[`terraform.tfvars.example`](terraform.tfvars.example) to `terraform.tfvars` first. `make`
lists every target; each is a short [`Makefile`](Makefile) recipe you can also run by hand.

## Developer guide

The system nodes are tainted, so Karpenter provisions every workload. The pod spec chooses
the architecture and the capacity type. Full manifests are in [`examples/`](examples/).

**Run on x86.** Select amd64. Karpenter launches a node from the `x86` NodePool.

```yaml
spec:
  template:
    spec:
      nodeSelector:
        kubernetes.io/arch: amd64
```

**Run on Graviton.** Select arm64 and tolerate the `graviton` NodePool's taint. Karpenter
launches a node from that pool. The image needs an arm64 variant;
`docker buildx imagetools inspect <image>` lists its platforms.

```yaml
      nodeSelector:
        kubernetes.io/arch: arm64
      tolerations:
        - key: arch
          operator: Equal
          value: arm64
          effect: NoSchedule
```

**Multi-arch image, prefer Graviton.** Use a preferred node affinity and the same toleration.
Karpenter launches Graviton for pending pods and falls back to x86 only if it cannot. The
scheduler may still place a pod on an existing x86 node that has free room.

```yaml
      affinity:
        nodeAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              preference:
                matchExpressions:
                  - key: kubernetes.io/arch
                    operator: In
                    values: ["arm64"]
```

**Spot or on-demand.** Both pools allow both. Karpenter launches Spot when it can and falls
back to on-demand. To pin the capacity type, add the label:

```yaml
      nodeSelector:
        kubernetes.io/arch: amd64
        karpenter.sh/capacity-type: on-demand   # or "spot": never on-demand, stays Pending without Spot capacity
```

**No selector, no toleration** lands on x86. The pool weights (50 against 10) make Karpenter
launch x86 for the pod, and the taint keeps it off existing Graviton nodes. An amd64-only
image on arm64 crash-loops with `exec format error`, so the default is the safe architecture.
Multi-arch images are still the recommendation: they run on either pool.

**Try it and verify.** `make demo` applies [`examples/`](examples/) (a locked-down `demo`
namespace and the Deployments `demo-x86`, `demo-graviton`, `demo-multiarch`), waits for
them, and prints the nodes and each pod's first log line. By hand:

```bash
kubectl get nodes -L kubernetes.io/arch,karpenter.sh/capacity-type,node.kubernetes.io/instance-type
kubectl get nodeclaims
kubectl -n demo logs deploy/demo-graviton   # arch=aarch64 node=ip-10-0-...
kubectl -n demo logs deploy/demo-x86        # arch=x86_64 node=ip-10-0-...
```

The capacity type (`spot` or `on-demand`) is the node label in the first command; the system
nodes have none, because Karpenter does not manage them. `make demo-clean` removes the workloads.

## Teardown

```bash
make down
```

Karpenter's nodes are not in Terraform state, so [`scripts/teardown.sh`](scripts/teardown.sh)
deletes the NodePools and waits for every NodeClaim to go before `terraform destroy`; after
about 30 minutes at most it stops without destroying anything. It is safe to re-run after a
partial destroy. Details and leftovers: [docs/operations.md](docs/operations.md#teardown).

## More

- [docs/design-decisions.md](docs/design-decisions.md): each choice and its reason, the
  trade-offs, and what was verified without AWS (no real `plan` or `apply` was run).
- [docs/operations.md](docs/operations.md): cost, Kubernetes upgrades, releasing a stuck
  state lock, teardown details and leftovers, removing the bootstrap stack.
- [docs/ci-cd.md](docs/ci-cd.md): the workflows in `terraform/.github/workflows/` (only
  `terraform/` and `architecture/` may sit at the root) and how to activate them safely.
- [docs/local-testing.md](docs/local-testing.md): every check, run locally without AWS.
- [docs/production-path.md](docs/production-path.md): from this POC to production.
