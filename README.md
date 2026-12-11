# Opsfleet assignment

Two deliverables, one folder each:

| Folder | Task | Start here |
|---|---|---|
| [`terraform/`](terraform/) | EKS 1.37 in a new dedicated VPC, plus Karpenter 1.15.4 with x86 and Graviton node pools (Spot first, on-demand fallback). Remote state, CI/CD workflows, tests and security scanning. | [terraform/README.md](terraform/README.md) |
| [`architecture/`](architecture/) | Cloud architecture for Innovate Inc. on AWS: accounts, network, compute, database, with diagrams. | [architecture/README.md](architecture/README.md) |

Nothing was deployed to AWS. Instead, everything was verified locally:

- `terraform test` with mocked providers;
- Helm unit tests;
- a kind cluster that validates the node pools and the examples against the real Karpenter CRDs;
- the linters and scanners the CI runs: tflint, checkov, gitleaks, actionlint and shellcheck.

## What I would add next

The assignment doesn't ask for any of this, so none of it is in the code. These are the next steps
I would take for a real client, roughly in order. For the cluster itself, the full list is in
[terraform/docs/production-path.md](terraform/docs/production-path.md).

### No manual changes to infrastructure

- **Turn the pipeline on.** The CI and deploy workflows are written and tested with actionlint. They
  sit in `terraform/.github/workflows/` because the assignment allows only two folders at the
  repository root, and GitHub runs workflows only from a root `.github/` folder. Once they are moved
  there ([steps](terraform/docs/ci-cd.md#6-move-the-workflows-to-the-repository-root-and-require-their-checks)), the pipeline is the only way to change infrastructure:
  - a pull request runs the checks and posts the plan;
  - a person reviews it;
  - merging to `main` plans the merged commit, a production reviewer approves that plan, and the
    apply job applies it only if a fresh plan has the same fingerprint, then checks that Karpenter
    and its node pools are ready.
- **No human write access.** People get read-only roles in the AWS accounts, and only the
  pipeline's apply role can change resources. A break-glass role, with an alarm on every use, covers
  emergencies.
- **Drift detection.** A nightly `terraform plan -detailed-exitcode` opens an issue whenever
  something was changed outside the pipeline.
- **Environments and promotion.** Apply the same code to dev, then staging, then prod. Each
  environment has its own state, its own CI roles and its own approvals.
- **Automated version updates.** Renovate opens pull requests for providers, modules, charts,
  actions and the Bottlerocket version, and the CI checks gate each one.

### Protection mechanisms

- **Branch rules on `main`:**
  - pull requests with at least one approving review;
  - CODEOWNERS for `terraform/`;
  - required status checks;
  - signed commits;
  - no force pushes or branch deletion.
- **Approval gate for production.** Required reviewers on the `production` GitHub environment, so a
  merge alone cannot change prod.
- **Policy as code on the plan.** OPA/Conftest rules on the plan JSON block:
  - destroying protected resources;
  - public endpoints;
  - unencrypted or untagged resources.

  Infracost posts the monthly cost change on each pull request.
- **Least privilege for the pipeline.** Replace `AdministratorAccess` on the apply role with scoped
  policies, generated from CloudTrail with IAM Access Analyzer and proven by an apply, an upgrade
  and a destroy in a sandbox account. Put a permissions boundary on every IAM role the pipeline
  creates.
- **Protected state and critical resources:**
  - `prevent_destroy` on the state bucket and its KMS key;
  - state replicated to a second Region;
  - deletion protection wherever AWS offers it.
- **Organization guardrails.** Service control policies deny turning off CloudTrail, GuardDuty or
  Config, deny unused Regions and deny root-user actions. See
  [architecture/README.md](architecture/README.md#1-cloud-environment-structure).

### Proving it on real AWS

- **End-to-end test in a sandbox account.** A scheduled job runs the full cycle, with Terratest or a
  scripted kubectl check:
  - apply the stack;
  - run the example deployments on x86 and Graviton;
  - check that they land on Spot nodes of the right architecture;
  - destroy everything.
- **Spot interruption drill.** AWS Fault Injection Service sends Spot interruption notices to
  Karpenter's nodes, to show that pods move without downtime.
- **Runtime platform:**
  - Argo CD for in-cluster resources;
  - metrics, logs and alerts;
  - GuardDuty runtime monitoring;
  - admission policies with Kyverno.

  The target state is in [architecture/README.md](architecture/README.md).
