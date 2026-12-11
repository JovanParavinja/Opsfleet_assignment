# Innovate Inc.: cloud architecture on AWS

This document recommends how Innovate Inc. should run its web application (React single-page app,
Python/Flask REST API, PostgreSQL) on Amazon Web Services (AWS). For each trade-off it says what we
chose, why, and what we gave up. Each core area follows the same pattern:
**Recommendation → Why → What AWS manages vs what you manage → Alternatives considered**.
Specialist terms are in the [Glossary](#glossary); build-level detail is in the
[Appendix](#appendix-implementation-notes).

Contents: [Summary](#executive-summary) · [Assumptions](#assumptions) ·
[1. Environments](#1-cloud-environment-structure) · [2. Network](#2-network-design) ·
[3. Compute](#3-compute-platform) · [4. Database](#4-database) · [5. Security](#5-security-and-compliance) ·
[6. CI/CD](#6-cicd-and-gitops) · [7. Observability](#7-observability) · [8. Cost](#8-cost) ·
[9. Roadmap](#9-phased-roadmap) · [Glossary](#glossary) · [Appendix](#appendix-implementation-notes)

## Executive summary

- **Eight AWS accounts under AWS Control Tower,** isolating dev, staging and prod from each other
  and from logs, security tooling and backups; single sign-on, no long-lived keys.
- **Only the CDN is public for user traffic.** Users reach the app through Amazon CloudFront with a
  web application firewall; load balancer, nodes and database have no public address and span
  several Availability Zones (separate data centres).
- **Amazon EKS (managed Kubernetes) with Karpenter,** Graviton (Arm) first, Spot for bursts and
  non-production; a small day-one toolset, extended when measured triggers fire. The React app is
  served from S3 and CloudFront.
- **GitOps delivery.** GitHub Actions builds, scans and signs images; Argo CD deploys them. Dev
  deploys automatically; staging pull requests merge when smoke tests pass; prod pull requests need
  green staging integration tests and a second engineer's approval.
- **Aurora PostgreSQL Serverless v2 behind RDS Proxy,** with 35 days of point-in-time recovery and
  locked backup copies in another account and Region.
- **Disaster recovery:** automatic across Availability Zones. A lost Region is restored from backups
  within hours into a second Region prepared in advance, or in under an hour once Phase 2 adds a
  standby.
- **About USD 2,300–3,000 a month for three environments in Phase 1** (order of magnitude);
  measured traffic triggers Phases 2 and 3.

![High-level architecture: CloudFront with WAF in front; the React app from S3; the API on EKS behind an internal load balancer; RDS Proxy to the Aurora writer, reader as failover target; GitHub Actions pushes images to ECR and Argo CD pulls from the GitOps repo](diagrams/hld.png)

*Figure 1. High-level diagram: production environment and delivery pipeline.*

## Assumptions

| # | Assumption | What changes if it is wrong |
|---|---|---|
| A1 | Most users are in North America: primary Region `us-east-1`, disaster recovery (DR) Region `us-west-2`. | For EU users or data residency, use EU Regions; the design is unchanged. |
| A2 | No named regulation yet, but the data includes sensitive personal data (PII); we build SOC 2 and GDPR-ready. | HIPAA or PCI adds dedicated accounts for regulated data, database activity streams (provisioned Aurora only) and egress filtering from day one. |
| A3 | 2–5 engineers and no dedicated operations staff: managed services first and a small day-one toolset ([3](#3-compute-platform)). | With no Kubernetes skills at all, use EKS Auto Mode or outside support. |
| A4 | The API is stateless; sessions live in tokens or the database. | Add ElastiCache early; avoid sticky sessions, which fight autoscaling and Spot. |
| A5 | "Millions of users" is a possibility, not a funded plan. | If hyper-growth is certain, start the Phase 2 standby at launch (database and cluster cost roughly doubles). |
| A6 | Phase 1 availability target is 99.9% a month. | 99.99% or a contractual SLA (service level agreement) brings Phase 2 forward and needs on-call staffing. |
| A7 | Code and CI live on GitHub. | Another CI platform changes the tooling (OIDC federation works the same way), not the design. |

## 1. Cloud environment structure

### Recommendation

Use **AWS Organizations** with an **AWS Control Tower** landing zone: it sets up the accounts, an
organization-wide audit trail and guardrails, and builds every new account from the same baseline.
People sign in through **IAM Identity Center** (single sign-on with MFA), with no long-lived access
keys. The only IAM users are two break-glass users in the management account (hardware MFA, no
access keys, alarmed on use), which also cover an Identity Center outage; its home Region is
`us-east-1`. Billing is consolidated.

| Account | Organizational unit (OU) | Purpose |
|---|---|---|
| Management | Root | Organizations, Control Tower, Identity Center, billing. No workloads; very few people can access it. |
| Log Archive | Security | Organization CloudTrail, AWS Config and VPC Flow Logs, stored in S3 with Object Lock. |
| Audit (security tooling) | Security | Delegated admin for GuardDuty, Security Hub, Inspector and IAM Access Analyzer. |
| Backup | Security | AWS Backup vault with Vault Lock in `us-west-2` for copies of prod backups, which survive a compromised prod account or the loss of `us-east-1`. |
| Shared Services | Infrastructure | Amazon ECR (the one container registry), Route 53 public zones and the CI roles GitHub assumes through OpenID Connect (OIDC). |
| Dev, Staging, Prod | Workloads | One EKS cluster and one Aurora cluster each. Only Prod holds real customer data. |

![AWS Organizations structure: management account at the root; Security, Infrastructure and Workloads OUs with their accounts; service control policies at OU level; IAM Identity Center for sign-in](diagrams/accounts.png)

*Figure 2. Accounts, organizational units, guardrails and single sign-on.*

**Guardrails.** Service control policies (SCPs) are organization rules that even an account
administrator cannot override:

- Accounts cannot leave the organization, and nobody can disable CloudTrail, Config, GuardDuty or
  Security Hub.
- Only `us-east-1`, `us-west-2` and global services are allowed; no root-user activity in member
  accounts (root credentials are removed centrally).
- EC2 must use IMDSv2 (token-protected instance metadata).
- EBS (disk) encryption by default is on in every account and Region and cannot be turned off. SCPs
  deny unencrypted RDS or Aurora storage and require SSE-KMS (S3 encryption with AWS Key Management
  Service keys) where customer-managed keys are needed; S3 already encrypts every new object.

**Access and billing.** Developers have full access in dev, read-only in staging and view-only in
prod (no data reads). Platform administrators get time-limited elevated access to prod; otherwise
production changes go through pipelines. Tag policies require `app`, `env` and `team` tags; each
account has a budget, and Cost Anomaly Detection watches spend.

### Why

- **Blast radius:** a leaked dev credential cannot reach prod data; an account is AWS's strongest
  isolation boundary.
- **Audit evidence:** logs and backups sit where workload admins cannot change them, as SOC 2
  auditors expect.
- **Cheap now, painful later:** Control Tower is free (you pay for the services it enables) and
  splits cost per environment; moving a live product into accounts later means migrating data and
  DNS under pressure.

### What AWS manages vs what you manage

| AWS manages | You manage |
|---|---|
| Control Tower baseline and drift detection, Organizations, Identity Center, organization trail delivery, SCP enforcement | Account requests, permission sets and groups, guardrail exceptions, quarterly access and budget reviews |

### Alternatives considered

- **One account with tag- and IAM-based separation:** cheapest, but one leaked admin credential
  exposes prod.
- **Two accounts (prod and non-prod):** better, but logs and backups would share admins with
  workloads.
- **Landing Zone Accelerator on AWS:** more built-in controls for regulated industries, but heavier
  to run. Revisit if a regulator asks.

## 2. Network design

### Recommendation

Each workload account gets its own VPC, with non-overlapping ranges so VPCs can be connected later:
dev `10.10.0.0/16`, staging `10.20.0.0/16`, prod `10.30.0.0/16`, and prod DR in `us-west-2`
`10.40.0.0/16` (an idle load balancer until Phase 2; see [4](#4-database)). Each spans **three
Availability Zones (AZs)** with three subnet tiers, plus small control-plane subnets:

| Tier | Size per AZ | Contents | Internet route |
|---|---|---|---|
| Public | /24 | NAT gateways only | Direct |
| Private-app | /18 | EKS nodes and pods, internal Application Load Balancer (ALB), VPC endpoint interfaces, Client VPN network associations (staff access) | Outbound only, through NAT |
| Private-data | /24 | Aurora, RDS Proxy, ElastiCache later | None |
| Control plane | /24 | EKS control-plane network interfaces only | None |

Every pod gets a VPC IP address, hence the large app subnets (about 16,000 addresses per AZ); a
secondary `100.64.0.0/16` range can be added later without renumbering.

![Production VPC across three AZs: NAT gateways in public subnets; internal ALB, EKS nodes, VPC endpoints and staff Client VPN in private-app subnets; RDS Proxy and Aurora in private-data subnets](diagrams/network.png)

*Figure 3. Production VPC layout and traffic entry points.*

**Request path**

1. Route 53 resolves the domain to **CloudFront**, which terminates TLS. **AWS WAF** applies AWS
   managed rules and per-IP rate limits; Shield Standard DDoS protection is included at no cost.
2. The React files come from a private S3 bucket that only CloudFront can read (Origin Access
   Control).
3. `/api/*` goes through a **CloudFront VPC origin** to an **internal ALB** with no public IP, whose
   security group admits only CloudFront's managed security group. CloudFront connects over HTTPS
   only, using an ACM (AWS Certificate Manager) certificate on the ALB and TLS 1.2 or later.
4. The ALB forwards requests to the API pods inside the VPC; security groups for pods and
   NetworkPolicies restrict who can reach them. Terraform owns the ALB, so CloudFront always has a
   stable target; the AWS Load Balancer Controller only registers pods with it (TargetGroupBinding).
5. Pods reach RDS Proxy and then Aurora over TLS.

The distribution, its WAF web ACL and the `us-east-1` ACM certificate live in the Prod account;
after a prod-account compromise, Terraform creates a new distribution in the clean account and
Route 53 (Shared Services) repoints the alias ([Appendix A](#a-region-switch-mechanics)).

**Egress.** Prod has one NAT gateway per AZ, so losing an AZ does not cut outbound traffic
elsewhere; dev and staging have one each. A free S3 gateway endpoint keeps image layers off NAT.
Prod adds interface endpoints for ECR, STS, EKS Auth, Secrets Manager, KMS, CloudWatch Logs and SSM
(about USD 175 a month) so that a stolen pod credential is useless outside the VPC
([Appendix D](#d-network-controls)); low-volume AWS API calls not on the list (for example,
Karpenter's EC2 and SQS calls) use the NAT gateway.

**Security layers**

- **Edge:** CloudFront is the only public entry for user traffic, behind WAF and Shield; staff use
  AWS Client VPN, the other internet-facing endpoint, to reach the private Kubernetes API.
- **Inside the VPC:** security groups chained by reference (CloudFront → ALB → API pods → RDS Proxy
  → Aurora), default-deny NetworkPolicies and network ACLs on data subnets
  ([Appendix D](#d-network-controls)).
- **Detection:** VPC Flow Logs go to Log Archive; GuardDuty watches network, DNS, EKS and Aurora
  activity.

### Why

Defence in depth: one mistake, such as an over-broad security group, does not expose data, because
other layers still hold. Three AZs let the system lose a data centre without an outage.

### What AWS manages vs what you manage

| AWS manages | You manage |
|---|---|
| Availability of CloudFront, WAF, Shield Standard, NAT, load balancers and endpoints; edge DDoS mitigation | CIDR plan and routing (Terraform), security group and NetworkPolicy rules, WAF tuning, VPN access, reviewing flow logs and findings |

### Alternatives considered

- **Internet-facing ALB limited to CloudFront's IP prefix list plus a secret header:** the usual
  pattern before VPC origins, but the ALB stays publicly addressable and the secret needs rotating.
- **One NAT gateway in prod:** saves about USD 65 a month, but one AZ outage would cut egress
  everywhere.
- **IPv6 for pods:** no IP exhaustion, but complexity the team does not need yet.

## 3. Compute platform

### Recommendation

**Amazon EKS**, one cluster per environment from the same Terraform modules, on the newest
Kubernetes version in EKS standard support (1.37 today). We upgrade at every minor release (about
three a year), staging first, because extended support costs USD 0.60 per cluster-hour instead of
0.10.

**Already codified:** the Phase 1 compute layer (VPC, EKS, Karpenter, Pod Identity, KMS-encrypted
secrets) is a tested Terraform proof of concept in [`../terraform/`](../terraform/), not deployed to
AWS; the production changes to it are in [Appendix B](#b-cluster-add-ons-and-in-cluster-security).

**Nodes**

| Node pool | Runs | Instances | Capacity |
|---|---|---|---|
| System: EKS managed node group, 2–3 nodes, tainted `CriticalAddonsOnly` | Karpenter, CoreDNS, Argo CD, Load Balancer Controller, External Secrets, Kyverno, metrics-server | Graviton (for example m7g.large), Bottlerocket OS | On-demand |
| Karpenter `graviton`, default for apps | Application pods | arm64; c, m and r families from generation 6; many sizes | Prod: on-demand base plus Spot for burst. Dev and staging: Spot only |
| Karpenter `x86`, fallback | Images that are not multi-arch; Graviton capacity shortfalls | amd64 | As above |

The system group exists because Karpenter must not run on nodes it manages; DaemonSets (VPC CNI,
kube-proxy, Pod Identity Agent, Fluent Bit and the AWS Distro for OpenTelemetry (ADOT) collector)
run on every node. In prod, an on-demand NodePool sized to the baseline fills first, then Karpenter
adds Spot, which is much cheaper but can be reclaimed with two minutes' warning; Karpenter gets the
warning through an SQS queue and drains the node.

**Scaling and resource allocation**

- **Pods:** a Horizontal Pod Autoscaler (HPA) scales the API on CPU. Prod keeps at least three
  replicas, spread across AZs and capacity types (topology spread constraints); a
  PodDisruptionBudget keeps two running, and pods that are not Ready never block a node drain
  ([Appendix B](#b-cluster-add-ons-and-in-cluster-security)).
- **Nodes:** Karpenter launches right-sized nodes for pending pods, consolidates underused ones (at
  most 10% at a time) and replaces every node within 30 days.
- **Requests and limits:** set from observed usage; no CPU limit on the API, because throttling
  hurts latency ([Appendix B](#b-cluster-add-ons-and-in-cluster-security)).

**At launch, and when a trigger fires.** A team of 2–5 should run only what it needs on day one:

- **At launch:** Argo CD (rolling updates gated by readiness probes; rollback is a Git revert), the
  HPA with metrics-server, Karpenter, the AWS Load Balancer Controller, External Secrets Operator,
  Kyverno, Fluent Bit, and the ADOT collector with kube-state-metrics
  ([Appendix B](#b-cluster-add-ons-and-in-cluster-security)).
- **When a trigger fires:** Argo Rollouts canaries with automated analysis, once prod API traffic
  stays above roughly 100 requests a minute ([Appendix C](#c-canary-releases-with-argo-rollouts)).
  At a few hundred users a day, a 10% canary sees only a handful of requests per analysis window,
  too few to judge a release. KEDA (Kubernetes Event-Driven Autoscaling) arrives with the Phase 2
  SQS queue workers and scales only them, so it never competes with the API's HPA.

**Containerization and registry.** Multi-stage, non-root images on a slim Python base pinned by
digest, built for amd64 and arm64 so Graviton works. Each build produces an SBOM (software bill of
materials) and a Trivy scan and is signed with cosign keyless (GitHub OIDC identity, so no keys to
guard). Images go to Amazon ECR in Shared Services (immutable tags, Amazon Inspector scanning),
tagged with the git SHA; we build once and promote the same digest through Git
([6](#6-cicd-and-gitops); details in [Appendix E](#e-container-build-and-registry)).

### Why

- **AWS runs the control plane** (API servers and etcd across three AZs, under an SLA); the team runs
  only workloads.
- **Karpenter suits fast growth:** no node groups to pre-size, and it picks the cheapest fitting
  instance from a wide pool, which also keeps Spot available.
- **Graviton saves money:** AWS quotes up to 40% better price-performance than comparable x86, and
  Python runs natively on Arm.

### What AWS manages vs what you manage

| AWS manages | You manage |
|---|---|
| Control plane availability and patching; version upgrades when you trigger them; EKS add-on and Bottlerocket builds; EC2 hardware; ECR and Inspector | When to upgrade; node rotation policy (automated by Karpenter); add-ons through Argo CD; manifests, requests, autoscaling; image contents and vulnerability fixes; Kubernetes RBAC (role-based access control) |

### Alternatives considered

- **EKS Auto Mode:** AWS runs Karpenter, the core add-ons and the node OS, but adds a per-instance
  fee that Spot and Savings Plans do not reduce, with less control over AMI timing and add-on
  versions. A valid later switch; workloads do not change.
- **ECS on Fargate:** simpler for one API, but Innovate asked for Kubernetes, and Argo CD, KEDA and
  Kyverno are Kubernetes-only.
- **Fargate for EKS pods:** no nodes to manage, but no Spot or Graviton bin-packing, no DaemonSets,
  and slower pod starts.

## 4. Database

### Recommendation

**Amazon Aurora PostgreSQL** (latest supported major version) on **Serverless v2** instances, which
scale in Aurora capacity units (ACUs, about 2 GiB of memory with matching CPU each), billed per
second, up to 256 ACUs per instance.

| Environment | Instances | Capacity (start) | Notes |
|---|---|---|---|
| Prod | Writer plus a reader in another AZ | 2–64 ACU | Reader in promotion tier 1 scales with the writer, ready to take over. 2 ACU is AWS's recommended floor with performance monitoring on. |
| Staging | One writer | 0.5–8 ACU | Masked or synthetic data only. RDS Proxy, as in prod |
| Dev | One writer | 0–4 ACU | Pauses when idle (no RDS Proxy); resumes in up to about 15 s |

**Connections and credentials.** **RDS Proxy** pools connections, so many pods times gunicorn
workers cannot exhaust the database, and holds connections open through a failover (AWS cites up to
66% faster Aurora failover). It runs in prod and staging, so staging tests prod's connection path;
dev connects directly so its Aurora can auto-pause. The API signs in with its Pod Identity role, and
RDS Proxy uses **end-to-end IAM authentication** (client to proxy and proxy to database), so no
database passwords or per-user database secrets exist; the master credentials stay in Secrets
Manager, rotated, for break-glass only.

**Security.** Aurora sits in private-data subnets, reachable only from RDS Proxy (in dev, the API
pods), with TLS enforced, a customer-managed KMS key and `pgaudit` logging of schema, role and
PII-table access.

**Backups.** Point-in-time recovery (PITR) restores to any second in the last 35 days. AWS Backup
copies daily snapshots, cross-Region and cross-account in one action, to the Backup account's
`us-west-2` vault, covering both Region loss and a compromised prod account. **Vault Lock in
compliance mode** stops anyone (your admins, an attacker, or AWS) deleting copies within their
35-day retention. Restores are tested monthly and a full DR drill runs quarterly. Between tests,
alarms watch the jobs themselves: a backup or copy job that fails, expires or is aborted pages
on-call through EventBridge, and an alarm in the Backup account fires if no new copy has landed
there for 26 hours ([Appendix G](#g-database-details)).

**High availability.** Aurora keeps six copies of the data across three AZs. If the writer fails,
Aurora promotes the reader, typically in under 60 seconds, per AWS
([Appendix G](#g-database-details)).

**Disaster recovery**

![Disaster recovery: CloudFront picks the API Region; a standby VPC and locked backup copies in us-west-2](diagrams/dr.png)

*Figure 4. Disaster recovery: Phase 1 in outline, Phase 2 additions tinted.*

The recovery point objective (RPO) is the data you can lose; the recovery time objective (RTO) is
how long you can be down. Both are targets, verified in drills.

| Failure | Phase 1 (launch): RPO / RTO | Phase 2+: RPO / RTO |
|---|---|---|
| Pod or node | 0 / seconds | Same |
| Availability Zone | 0 / typically under 60 s for the database; the app keeps running in two AZs | Same |
| Bad release | 0 / minutes (Git revert; automated canary rollback once enabled) | Same |
| Data corruption or deletion | The second before the event (within 35 days) / about 1–2 h (PITR, then switch) | Same |
| Region outage | Up to 24 h (last daily copy) / 4–8 h (restore, then Terraform the stack in `us-west-2`) | Typically seconds / under 1 h |
| Compromised prod account | Up to 24 h / hours (restore the locked copy into a clean account, where a new CloudFront distribution takes over the domain) | Same |

**Switching Regions.** A CloudFront Function on `/api/*` reads a KeyValueStore flag and sends API
requests to the `us-east-1` or the `us-west-2` internal ALB, both registered as VPC origins in
advance, so failover changes no CloudFront or Route 53 configuration. A Lambda step in an ARC
(Application Recovery Controller) Region switch plan, or a runbook, flips the flag
([Appendix A](#a-region-switch-mechanics)).

**Phase 1 DR prerequisites.** Recovery from a Region loss must not depend on `us-east-1`, so Phase 1
already creates the following with Terraform (about USD 10 a month, included in [8](#8-cost)):

- **Terraform state** for the `us-west-2` stack, in its own bucket in `us-west-2`.
- **Identities, keys and copies:** DR IAM roles (IAM changes go through a control plane in
  `us-east-1`), KMS keys in `us-west-2` (or multi-Region replicas), a prod-account backup vault in
  `us-west-2`, ECR replication and Secrets Manager replicas.
- **A way in:** Identity Center's home Region is `us-east-1`, so responders use the break-glass IAM
  users ([1](#1-cloud-environment-structure)); a CodeBuild runner defined in the DR VPC reaches the
  private cluster API.
- **Network:** the DR VPC has an internet gateway attached (CloudFront VPC origins require one,
  though no route uses it) but no NAT gateways or endpoints until Phase 2; the recovery Terraform
  adds them first, since the runner needs NAT.
- **Runbook step:** copy the latest recovery point from the Backup-account vault into the
  prod-account vault in `us-west-2` (AWS Backup restores only in the account holding the copy), then
  restore.

**Phase 2** adds Aurora Global Database (replication lag typically under a second, managed failover
in minutes) and a pilot-light EKS cluster, with NAT and endpoints, from the same Terraform. The
Region switch plan then promotes the database, scales the cluster and flips the flag.

### Why

- **Serverless v2 fits unknown growth:** small at launch, large at peak, no resizing.
- **Room to grow:** up to 15 readers on shared storage, Global Database for cross-Region DR, fast
  clones for testing, and Limitless Database for sharding if ever needed.

### What AWS manages vs what you manage

| AWS manages | You manage |
|---|---|
| Hardware, storage replication, minor patching (in your window), continuous backups, failover, Serverless scaling, RDS Proxy | Schema and migrations, indexes and queries, capacity range, major upgrades (blue/green), retention and restore tests, users and IAM policies, DR drills |

### Alternatives considered

- **RDS for PostgreSQL Multi-AZ instance:** cheapest HA, but the standby serves no reads and
  failover takes one to two minutes.
- **RDS Multi-AZ DB cluster:** two readers, no Global Database, and AWS Backup cannot copy its
  backups across accounts or Regions, which removes our ransomware protection.
- **PostgreSQL on EKS (for example CloudNativePG):** cheaper per hour, but a small team would own
  replication, backups and failover of its most valuable data.
- **Aurora DSQL:** distributed and serverless, but its PostgreSQL differences need application
  changes.

## 5. Security and compliance

The controls for SOC 2 and GDPR are in place from day one, so certification later is evidence
gathering, not re-architecture. Sections 1–4 and 6 describe them; the "What AWS manages vs what you
manage" tables show the shared-responsibility line. In addition, Security Hub CSPM (cloud security
posture management) checks every account against the CIS and AWS Foundational Security Best
Practices standards, its findings and GuardDuty's and Inspector's go through EventBridge to on-call,
and Amazon Macie scans S3 for PII from Phase 2.

**GDPR:** collect only what is needed, tag PII, and run deletion jobs for erasure requests. Deleted
records leave backups as those age out: 35 days for PITR and for the locked copies (configurable).
AWS's GDPR Data Processing Addendum is part of the AWS Service Terms, so it applies automatically.

## 6. CI/CD and GitOps

There are three repositories: app (code and Dockerfile), GitOps (Kubernetes manifests, one folder per
environment) and infrastructure (Terraform). The rule is **build once, promote the same image
digest**; prod changes only through Git.

```mermaid
flowchart TB
    subgraph ci["1. Build: GitHub Actions on the app repo"]
        direction LR
        pr["Pull request"] --> checks["Lint, unit tests, CodeQL,<br/>dependency scan, Trivy"]
        checks -->|"review + green"| merge["Merge to main"]
        merge --> build["Multi-arch build,<br/>SBOM, cosign sign"]
    end

    ecr[("Amazon ECR, Shared Services<br/>immutable tag = git SHA")]

    subgraph gitops["2. Promote: pull requests in the GitOps repo"]
        direction LR
        gdev["envs/dev<br/>bot commit, auto-merged"] -->|"dev smoke tests pass:<br/>auto-merged"| gstg["envs/staging"]
        gstg -->|"staging integration<br/>tests pass + approval<br/>by a second engineer"| gprod["envs/prod"]
    end

    subgraph deploy["3. Deploy: Argo CD in each cluster pulls its own folder"]
        direction LR
        dev["dev cluster"] ~~~ stg["staging cluster"] ~~~ prod["prod cluster<br/>rolling update,<br/>readiness-gated"]
    end

    ci -->|"push image"| ecr
    ci -->|"new image digest"| gitops
    gitops -.->|"Argo CD sync"| deploy
    ecr -.->|"pull; Kyverno verifies signature"| deploy
```

*Figure 5. CI/CD and GitOps promotion flow.*

1. **Pull request:** the checks shown (pytest and Jest unit tests; Trivy scans a test image for
   vulnerabilities and secrets) plus a gitleaks secret scan; merging needs a review and green
   checks.
2. **Merge to `main`:** CI pushes the signed multi-arch image as `:<git-sha>`; a bot commits its
   digest to `envs/dev`, which deploys automatically.
3. **Dev to staging:** when dev smoke tests pass, a pull request promoting the digest to staging
   opens and merges automatically.
4. **Staging to prod:** the prod pull request needs green staging integration tests and a second
   engineer's approval (CODEOWNERS).
5. **Prod rollout:** a rolling update in which new pods get traffic only after their readiness
   probes pass; rollback is a Git revert. Automated canaries come with the traffic trigger
   ([Appendix C](#c-canary-releases-with-argo-rollouts)).

**Also through Git:** database migrations (an Argo CD PreSync Job, using expand/contract changes so
old and new code both work), SPA releases to versioned S3 prefixes, and Terraform, which plans on
every pull request and applies on merge; prod applies need approval and run on a runner inside the
VPC. Pipeline details: [Appendix F](#f-delivery-details).

**Secrets never enter Git or images.** GitHub push protection rejects a push that contains a
recognised credential, and gitleaks checks every pull request as well. A secret the build needs
(for example, a private package token) reaches it only through a BuildKit secret mount, which hands
it to one build step without storing it; `ARG`, `ENV` or `COPY` would keep it in the image. If a
secret leaks anyway, we revoke and rotate it first, then clean the history
([Appendix E](#e-container-build-and-registry)).

**Alternatives:**

- **Push deploys from CI:** CI would need admin credentials and network access to a private cluster.
- **Flux:** equally capable; Argo CD's UI suits a team new to Kubernetes.
- **EKS Capability for Argo CD:** AWS runs and upgrades Argo CD outside the cluster, which cuts
  operational load, for about USD 22 a month per cluster plus about USD 1 a month per Argo CD
  Application. We start self-hosted (no per-Application fee, the same setup in every cluster) and
  can switch without changing manifests if upkeep becomes a burden.

## 7. Observability

- **Metrics:** the ADOT collector sends to Amazon Managed Service for Prometheus, viewed in Amazon
  Managed Grafana, both run by AWS.
- **Logs:** Fluent Bit ships structured JSON to CloudWatch Logs, kept 14, 30 and 90 days in dev,
  staging and prod. No PII in logs.
- **Traces:** OpenTelemetry to AWS X-Ray, from the ALB through the API to the database. CloudWatch
  RUM covers the browser in Phase 2.
- **SLOs (service level objectives, our internal targets):** 99.9% monthly availability (about 43
  minutes of error budget) and p95 latency under 300 ms. Alerts fire on error-budget burn and route
  to Slack and an on-call tool, so people are paged only for problems users feel.
- **Unattended work:** anything that runs on a schedule or from a queue alerts when it fails *and*
  when it silently stops: backup and copy jobs ([4](#4-database)); Kubernetes CronJobs (for
  example, batched GDPR erasure runs) whose last successful run is older than their schedule
  allows; and every queue and dead-letter queue, on depth and oldest-message age (Karpenter's Spot
  interruption queue now, the Phase 2 worker queues later).
- **Monitoring the monitoring:** an always-firing *watchdog* alert travels the whole alert path to
  the on-call tool's heartbeat check, which pages if it stops arriving (a dead man's switch). Each
  scrape target alerts when it is down or missing, each service's log group alarms when ingestion
  drops to zero, and Fluent Bit buffers to a capped area of disk, so a CloudWatch Logs outage drops
  the oldest logs instead of filling the node's disk ([Appendix I](#i-alerting-details)).
- **Database:** CloudWatch Database Insights, plus alarms on ACU usage, replica lag and proxy
  connections.

## 8. Cost

**Order-of-magnitude estimate for Phase 1, USD per month.** Based on us-east-1 on-demand list prices
at the time of writing and launch traffic (a few hundred users a day, under 100 GB of data). It
excludes the AWS Support plan, taxes, third-party tools and startup credits. Validate it in the AWS
Pricing Calculator before committing. Line items are in [Appendix H](#h-cost-breakdown).

| Scope | Per month | Largest items |
|---|---|---|
| Prod | ~1,450–1,750 | Aurora writer and reader (~400–550), nodes (~270), observability (~150–250), interface endpoints (~175), NAT gateways (~110), Client VPN (~80–100) |
| Dev + staging | ~660–840 | Nodes (~180–220), Aurora and RDS Proxy (~150–240), EKS control planes (~150) |
| Shared, security, backup | ~210–410 | GuardDuty, Security Hub CSPM, Config, Inspector, CloudTrail (~150–300) |
| **Total** | **roughly 2,300–3,000** | |

The biggest swing factors are Aurora minimum capacity, log and metric volume, and interface
endpoints. The Phase 1 DR prerequisites ([4](#4-database)) add about USD 10 a month; Phase 2 DR adds
roughly USD 1,500–2,500 (also order of magnitude).

**Cost levers**

1. Graviton by default, and Spot for non-prod and burst.
2. Karpenter consolidation everywhere, and Aurora auto-pause in dev.
3. Right-size from data (Vertical Pod Autoscaler recommendations, ACU metrics).
4. After about three months of stable baseline: Compute Savings Plans for nodes, Database Savings
   Plans for Aurora (up to 35% off for one year), I/O-Optimized once I/O passes about 25% of
   database spend, and provisioned instances where steady load makes them cheaper.
5. Budgets, anomaly detection and Karpenter CPU limits as guard rails.

## 9. Phased roadmap

Thresholds are starting values to review against real data. When one fires, we add that capability,
not the whole next phase.

| Phase | Scale | Add | Trigger |
|---|---|---|---|
| **1. Launch** | Hundreds to a few thousand users a day | This document: 8 accounts, 3 environments, EKS with the day-one toolset ([3](#3-compute-platform)), Aurora across 2 AZs, locked backups, DR prerequisites in `us-west-2`, GitOps, SLOs | Go-live |
| | | Argo Rollouts canaries with automated analysis | Prod API traffic steadily above about 100 requests a minute |
| **2. Growth** | Tens of thousands of users a day | More Aurora readers, read/write split | Writer above 70% of max ACU for 7 days, or reads dominate load |
| | | ElastiCache (Valkey) for hot reads | Repeated identical reads; p95 SLO at risk 3+ days |
| | | Aurora Global Database, pilot-light EKS in `us-west-2`, game days | 4–8 h of Region downtime no longer acceptable, or a contract needs a 1 h RTO |
| | | SQS queue workers, each queue with a dead-letter queue, scaled by KEDA | Over 10% of request time spent on non-interactive work |
| | | Amazon Macie scanning S3 for PII | PII starts landing in S3 (uploads, exports), or a SOC 2 or GDPR audit is scheduled |
| | | CloudWatch RUM (real-user monitoring in the browser) | Users report slowness or errors that server-side metrics do not show, or a frontend SLO is agreed |
| **3. Scale** | Millions of users | CloudFront caching of cacheable API responses | Read-heavy public endpoints dominate |
| | | Warm standby or active-active reads (extend the existing ARC Region switch plan) | Users in a second geography, or an RTO target in minutes |
| | | AWS Shield Advanced (monthly fee, one-year commitment; Shield Response Team access needs Business or Enterprise Support) | DDoS events, or revenue at risk justifies it |
| | | AWS Network Firewall for egress allow-listing | A compliance or security review requires it |
| | | Aurora Limitless Database or cell-based architecture | Writes near a single writer's ceiling after tuning, or blast radius too large |

**Decisions we need from Innovate:** confirm the Regions and any upcoming regulation (A1, A2); accept
the Phase 1 Region-loss position (up to 24 h of data, 4–8 h of downtime) or fund Phase 2 at launch;
agree the SLOs; name owners for security findings and monthly cost reviews.

## Glossary

| Term | Meaning |
|---|---|
| Break-glass access | Emergency sign-in (here, two locked-down IAM users) used only when normal single sign-on is unavailable; every use raises an alarm. |
| Bottlerocket | AWS's minimal Linux for container nodes: little to attack, updated as a whole image. |
| Canary release | Sending a small share of traffic to a new version first and widening it only while error rate and latency stay healthy. |
| CODEOWNERS | A GitHub file naming who must approve changes to given paths; here, prod changes need a second engineer. |
| Dead-letter queue | A side queue that keeps messages a consumer repeatedly failed to process, or events that could not be delivered, instead of losing them; here, any message arriving in one raises an alarm. |
| Dead man's switch | An alert that fires all the time on purpose (the watchdog); the on-call tool pages when it stops arriving, because that means the alerting path itself is broken. |
| EKS Pod Identity | Gives each Kubernetes service account its own IAM role, so pods get short-lived AWS credentials instead of stored keys. |
| Expand/contract migration | Changing a database schema in two releases: first add what the new code needs (expand) so old and new code both work, later remove what is no longer used (contract). |
| GitOps | Git holds the desired state of each environment, and a tool in the cluster (Argo CD) pulls and applies it, so every change is a reviewed commit and rollback is a revert. |
| KeyValueStore | A small CloudFront data store that CloudFront Functions read at the edge; here it holds the flag that picks the API Region. |
| Pilot light | A DR setup where the second Region keeps data replicated and core infrastructure minimal, and scales up only during failover. |
| PodDisruptionBudget | A Kubernetes rule limiting how many replicas planned disruptions (node upgrades, consolidation) may take down at once. |
| Readiness probe | A health check Kubernetes runs before sending traffic to a pod; a rolling update continues only as new pods pass it. |
| TargetGroupBinding | A Kubernetes resource that tells the AWS Load Balancer Controller to register pods in a load balancer target group that Terraform created. |
| Topology spread constraints | Kubernetes scheduling rules that spread replicas evenly across Availability Zones and capacity types. |
| VPC origin | A CloudFront origin that reaches a load balancer in a private subnet, so the load balancer needs no public address. |
| Warm standby | A DR setup where the second Region runs a scaled-down but working copy of production, ready to take traffic quickly. |

## Appendix: implementation notes

Detail behind the main sections, for the engineers who will build them.

### A. Region switch mechanics

Supports [2. Network design](#2-network-design) and [4. Database](#4-database). The API origin is a
VPC origin (a reference to a load balancer, not a DNS name), so Route 53 health checks cannot move
API traffic; Route 53 stays the DNS for the CloudFront alias, and the switch happens in CloudFront:

- A second VPC origin, for an internal ALB in the DR VPC (`10.40.0.0/16`) with its own ACM
  certificate in `us-west-2`, exists in advance (idle in Phase 1, about USD 20 a month), so recovery
  needs no CloudFront configuration change.
- A CloudFront Function on `/api/*` reads a CloudFront KeyValueStore flag and calls
  `selectRequestOriginById` to pick the `us-east-1` or `us-west-2` origin. A custom-action Lambda
  step in an ARC Region switch plan (ARC runs plans from the recovery Region), or a runbook, flips
  the flag.
- Optionally, an origin group (primary, then DR) fails over idempotent reads on its own; origin groups
  fail over only GET, HEAD and OPTIONS requests.
- **Known risk:** the CloudFront and Route 53 control planes run in `us-east-1`, our primary Region.
  Their data planes, including functions and origin failover, keep working when a control plane is
  impaired, so the switch changes no configuration; but the flag flip uses the KeyValueStore API, so
  we rehearse it in DR drills and game days.
- **Compromised prod account:** CloudFront cannot move a distribution between accounts, only its
  domain name. Terraform creates a new distribution, web ACL and certificate in the clean account.
  The domain name moves to it once a DNS TXT record proves ownership and the old distribution is
  disabled (through organization-level access), or through AWS Support if that is not possible;
  then Route 53 in Shared Services repoints the alias.

### B. Cluster add-ons and in-cluster security

Supports [3. Compute platform](#3-compute-platform).

- **Production changes to the proof of concept:** Graviton-first pool weights (the proof of concept
  defaults to x86 to run any image safely) plus an on-demand base pool in prod; /18 app subnets
  (proof of concept: /19) and a private-data tier; one NAT gateway per AZ, a private-only API
  endpoint, interface endpoints, and add-ons managed by Argo CD. Its tests use mocked providers,
  Helm unit tests and a kind cluster with the real Karpenter CRDs (custom resource definitions).
- **Kubernetes versions:** EKS standard support lasts 14 months per version (USD 0.10 per
  cluster-hour); extended support costs USD 0.60, hence an upgrade at every minor release.
- **Flask API:** gunicorn in a stateless Deployment with readiness and liveness probes. Secrets come
  from Secrets Manager through External Secrets Operator; the database uses IAM authentication, so
  there is no password ([4](#4-database)).
- **Add-on ownership:** Terraform installs the EKS-managed add-ons (VPC CNI, CoreDNS, kube-proxy, Pod
  Identity Agent). Argo CD manages the rest: Load Balancer Controller, External Secrets,
  metrics-server, Karpenter, Kyverno, Fluent Bit, the ADOT collector and kube-state-metrics. Argo
  Rollouts and KEDA join when their triggers fire.
- **Prod node capacity:** the on-demand base is its own NodePool with a higher weight and a CPU limit
  sized to the baseline load; once it is full, Karpenter launches burst capacity from the Spot pool.
- **Requests and limits:** every container declares requests, set from observed usage (the Vertical
  Pod Autoscaler only recommends). Memory limit equals memory request; the API has no CPU limit.
- **Namespace guardrails:** a LimitRange and a ResourceQuota per namespace; PriorityClasses protect
  the API from batch work.
- **Disruption budgets:** every PodDisruptionBudget sets `unhealthyPodEvictionPolicy: AlwaysAllow`
  (stable since Kubernetes 1.31). Under the default, `IfHealthyBudget`, a release whose pods
  crash-loop or never turn Ready leaves the application below its budget, so evictions are refused
  and drains for consolidation, Spot interruptions or upgrades wait on the broken release. With
  `AlwaysAllow`, pods that are not Ready can always be evicted; healthy pods stay protected.
- **Security:**
  - EKS Pod Identity gives each service account its own IAM role.
  - Pod Security Standard `restricted` in application namespaces; system namespaces use `baseline`,
    with documented exceptions for add-ons that need host access (VPC CNI, Fluent Bit).
  - In application namespaces, Kyverno admits only signed images from our ECR and rejects `:latest`.
  - Kubernetes Secrets are envelope-encrypted with KMS.
  - The prod CodeBuild runner reaches the private Kubernetes API through an EKS access entry.

### C. Canary releases with Argo Rollouts

Supports [6. CI/CD and GitOps](#6-cicd-and-gitops); enabled when prod API traffic stays above
roughly 100 requests a minute. The API Deployment becomes an Argo Rollouts `Rollout` running a
replica-ratio canary: replicas are scaled up for the rollout so the first step is small (one canary
pod among ten takes about 10% of requests). Automated analysis of error rate and p95 latency (the
response time 95% of requests beat), read from Prometheus, rolls back if they degrade; reverting the
Git commit still works too. Precise weighted ALB splitting comes later: Rollouts' ALB traffic
routing needs an Ingress- or Gateway-managed ALB, and here Terraform owns it.

### D. Network controls

Supports [2. Network design](#2-network-design).

- **Endpoint policies:** endpoint policies limit the interface endpoints to our organization, and KMS
  key policies and Secrets Manager resource policies deny the application roles any request not made
  through them (`aws:SourceVpce`; AWS services acting for us are exempt), so a stolen pod credential
  is useless outside the VPC. At Phase 1 volume the endpoints cost more than the NAT charges they
  save; we pay for this control. Calls that leave through NAT, such as Karpenter's EC2 and SQS
  calls, rely on IAM alone.
- **Pod-level controls:** *security groups for pods* let only the API pods, not every pod on a node,
  reach RDS Proxy. NetworkPolicies are default-deny per namespace and enforced natively by the VPC
  CNI (the EKS networking plugin).
- **Subnet and API controls:** network ACLs are stateless subnet-level filters on the data subnets.
  The prod Kubernetes API endpoint is private; engineers reach it through Client VPN with their
  Identity Center sign-in, and with GitOps, application CI never needs cluster access.
- **Detection detail:** GuardDuty covers network, DNS, EKS audit logs and runtime activity, and
  Aurora logins.

### E. Container build and registry

Supports [3. Compute platform](#3-compute-platform).

- **Build:** a slim or distroless Python base pinned by digest, non-root, with a read-only root
  filesystem; amd64 and arm64 images built with Buildx on native runners.
- **Supply chain:** the SBOM comes from Syft; the build fails on critical vulnerabilities that have a
  fix; cosign keyless signatures use the GitHub OIDC identity.
- **Amazon ECR in Shared Services:** tag immutability; Amazon Inspector scans on push and rescans
  when a relevant new CVE (publicly catalogued vulnerability) appears; lifecycle policies expire old
  images; workload accounts can pull; a pull-through cache mirrors public base images; images
  replicate to `us-west-2` for DR.
- **Secrets:** CI passes build secrets with BuildKit's `--secret` option and the Dockerfile reads
  them in `RUN --mount=type=secret`, so they never reach a layer or the image history. Docker's
  `SecretsUsedInArgOrEnv` build check, made fatal with `# check=error=true`, rejects secret-like
  `ARG` or `ENV` names. Trivy keeps secret scanning on for images (its default), so a credential
  baked into a layer fails the build. Push protection on private repositories needs GitHub Secret
  Protection (licensed per active committer); gitleaks adds rules for our own token formats.
- **When a secret leaks:** revoke and rotate it first, because clones, forks and cached pull
  request views keep old commits whatever we rewrite; check CloudTrail or the provider's logs for
  its use; then remove it from history with git-filter-repo and replace any affected images in ECR.

### F. Delivery details

Supports [6. CI/CD and GitOps](#6-cicd-and-gitops).

- **Migrations:** Alembic (Flask-Migrate) runs as an Argo CD PreSync Job. Changes follow the
  expand/contract pattern, so old and new code both work during a rollout.
- **SPA:** each build goes to a versioned S3 prefix and the CloudFront cache is invalidated;
  rollback points at the previous prefix.
- **Infrastructure:** Terraform runs in GitHub Actions through OIDC, planning on every pull request
  and applying on merge as in the proof of concept, with its own state and role per environment.
  Prod applies need approval and run on a CodeBuild-hosted runner inside the VPC with an EKS access
  entry, because the prod Kubernetes API is private.
- **Pipeline security:** actions are pinned by commit SHA, roles are least-privilege and scoped to
  one repository, and no application pipeline holds cluster credentials.

### G. Database details

Supports [4. Database](#4-database).

- **Capacity:** newer Aurora PostgreSQL engine versions allow up to 384 ACUs per Serverless v2
  instance.
- **Storage resilience:** Aurora accepts writes after losing two of the six copies and serves reads
  after losing three. AWS documents writer failover as typically under 60 seconds, often under 30.
- **Keys and snapshots:** the customer-managed KMS key is what allows sharing snapshots with the
  Backup account; TLS is enforced with `rds.force_ssl`.
- **Restore testing:** AWS Backup restore testing restores a snapshot monthly and runs a validation
  query against it.
- **Backup alerts:** in the prod account, an EventBridge rule matches `Backup Job State Change` and
  `Copy Job State Change` events in state `FAILED`, `ABORTED` or `EXPIRED` (a backup job that did
  not finish within its window) and sends them to on-call. AWS Backup sends these events on a
  best-effort basis, so absence is checked separately: in the Backup account, a scheduled Lambda
  function reads the newest recovery point in the locked vault (`ListRecoveryPointsByBackupVault`)
  and publishes its age. A CloudWatch alarm fires above 26 hours (the daily copy plus slack) and
  treats missing data as breaching, so a stopped checker alarms too. Because it measures where
  copies land, it also catches a backup plan deleted in a compromised prod account.
- **Dev without a proxy:** a cluster with an RDS Proxy does not auto-pause, so dev connects directly
  with IAM authentication.

### H. Cost breakdown

Supports [8. Cost](#8-cost). USD per month, same basis as the summary.

| Item | Basis | Prod | Dev + staging | Shared, security, backup |
|---|---|---|---|---|
| EKS control planes | USD 0.10 per cluster-hour | ~75 | ~150 | n/a |
| System nodes | 2 × m7g.large in prod; smaller elsewhere | ~120 | ~120 | n/a |
| Application nodes | Graviton; Spot in non-prod | ~150 | ~60–100 | n/a |
| Aurora Serverless v2 | Prod writer and reader averaging 2–3 ACU each; staging small; dev pauses | ~400–550 | ~60–150 | n/a |
| RDS Proxy | Per database ACU-hour, 8-ACU minimum; prod and staging only | ~90 | ~90 | n/a |
| NAT gateways | 3 in prod, 1 per non-prod VPC | ~110 | ~70 | n/a |
| Interface endpoints | 8 × 3 AZs, prod only | ~175 | n/a | n/a |
| Load balancers | One internal ALB per environment; idle DR ALB in prod | ~45 | ~40 | n/a |
| CloudFront, WAF, Route 53, S3 | Low traffic | ~30–50 | ~10 | ~10 |
| Observability | Logs, Prometheus, Grafana, X-Ray | ~150–250 | ~50–100 | n/a |
| Client VPN | One association, a few users | ~80–100 | n/a | n/a |
| Security services | GuardDuty, Security Hub CSPM, Config, Inspector, CloudTrail | n/a | n/a | ~150–300 |
| Backups, logs, registry, secrets | Snapshot copies, Log Archive, ECR, KMS; in prod also the DR prerequisites (`us-west-2` keys, secret and image replicas) | ~30 | ~10 | ~50–100 |
| **Subtotal** | | **~1,450–1,750** | **~660–840** | **~210–410** |
| **Total** | | | | **roughly 2,300–3,000** |

### I. Alerting details

Supports [7. Observability](#7-observability). Prometheus rules run in Amazon Managed Service for
Prometheus, whose alert manager sends to Amazon SNS; CloudWatch alarms and EventBridge rules use the
same SNS topics, which feed Slack and the on-call tool.

- **Watchdog:** a rule on `vector(1)` always fires, and the alert manager repeats it every few
  minutes (`repeat_interval`) to the on-call tool's heartbeat check, which pages after about 15
  minutes of silence. It proves that rule evaluation, the alert manager, SNS and the on-call
  integration all work.
- **Scrape targets:** `up == 0` catches a target that is down; `absent(up{job="..."})` catches one
  that has vanished from discovery, or a stopped ADOT collector.
- **CronJobs:** kube-state-metrics exposes `kube_cronjob_status_last_successful_time`; the alert
  fires when the time since it exceeds the schedule interval plus a grace period.
- **Queues:** CloudWatch alarms on `ApproximateNumberOfMessagesVisible` and
  `ApproximateAgeOfOldestMessage`, with thresholds from each consumer's normal processing time. A
  dead-letter queue alarms on its first message and keeps messages longer than its source queue,
  because a message moved from a standard queue keeps its original timestamp. The EventBridge rules
  that route alerts have dead-letter queues too.
- **Logs:** in prod, each service's log group alarms when `IncomingLogEvents` is zero for 15
  minutes, with missing data treated as breaching. Fluent Bit buffers on the node's disk
  (`storage.type filesystem`) with a cap per output (`storage.total_limit_size`); at the cap it
  discards the oldest chunks, so the buffer cannot fill the disk.
