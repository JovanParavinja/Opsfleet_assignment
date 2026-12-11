# CI/CD

Two GitHub Actions workflows live in
[`terraform/.github/workflows/`](../.github/workflows/):

- [`ci.yml`](../.github/workflows/ci.yml) runs every check and needs no cloud credentials.
- [`deploy.yml`](../.github/workflows/deploy.yml) plans on pull requests and on pushes to
  `main`, applies a push's plan after approval, exactly as reviewed, and checks that the
  deploy is live. It uses AWS credentials obtained through OIDC.

## Why the workflows are under `terraform/`

The submission rules allow only `terraform/` and `architecture/` at the repository root, so
a root `.github/` folder is not an option. GitHub reads workflows only from
`.github/workflows/` at the root, which means both workflows are inactive where they are.
They are written for the root location: they use `working-directory: terraform` and path
filters on `terraform/**` and `.github/workflows/`. Activating them means moving the folder,
as the last of the steps below; no workflow file needs to change.

## What CI checks (`ci.yml`)

It runs on pull requests and on pushes to `main` that touch `terraform/**` or the
workflows. The default token is read-only, every action is pinned to a commit SHA, and no
job needs AWS.

| Job                                      | Checks                                                                                                                                                                       |
| ---------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Terraform fmt, validate, test            | `terraform fmt -check`, then `init -backend=false`, `validate` and `test` (mocked providers) for the root and bootstrap stacks                                               |
| TFLint                                   | tflint with the AWS ruleset, recursive, including the registry modules                                                                                                       |
| Checkov                                  | Terraform and the rendered node-pool chart and examples; SARIF uploaded to code scanning (non-blocking, see below)                                                           |
| Node-pool chart and Kubernetes manifests | `helm lint --strict`, helm-unittest, then `scripts/validate-manifests.sh`: the example images (pinned by digest, amd64 and arm64), then kind against the real Karpenter CRDs |
| Shell scripts and Makefile               | shellcheck, and `scripts/tests/run.sh` (teardown, verify, plan fingerprint, image check, pinned versions, Makefile, workflow properties; all tools stubbed)                  |
| actionlint                               | the workflow files                                                                                                                                                           |
| Secret scan                              | gitleaks over the full git history                                                                                                                                           |

Checkov's findings fail the job in the scan step. The SARIF upload only feeds the Security
tab and runs with `continue-on-error`, because a private repository without GitHub Code
Security rejects it; the job has `actions: read`, which the upload needs in private
repositories.

`make ci` runs the same checks locally, actionlint included, with the same container images,
after `make tool-versions` has checked that the local Terraform, tflint and Helm are the
versions CI pins; see [local-testing.md](local-testing.md).

## What deploy does (`deploy.yml`)

- **Plan** runs on pull requests from branches of the same repository, and on pushes to
  `main` that change what the root stack is built from. Pull requests from forks get no
  OIDC token and are skipped; pushes that change only docs, tests, examples, scripts, local
  tooling, the bootstrap stack or `ci.yml` start nothing (the push path filters in
  `deploy.yml`). The job assumes the plan role and runs
  `terraform plan -lock=false -detailed-exitcode -out=tfplan`: a plan writes nothing, so it
  takes no state lock, and the plan role needs no write access to the state bucket. It
  writes the plan to the job summary, with sensitive values masked. On a pull request it
  also posts the plan as a single PR comment, which later runs update instead of adding new
  comments. On a push it outputs whether the plan has changes and the plan's fingerprint
  (below).
- **Apply** needs the plan job and runs only when the push's plan has changes, in the
  `production` GitHub environment. The environment's reviewers approve after reading the
  plan job's summary, and the job applies exactly that plan or nothing, see
  [Applying the reviewed plan](#applying-the-reviewed-plan). Then it checks that the deploy
  is live, see [Verifying the deploy](#verifying-the-deploy). A `terraform-apply`
  concurrency group runs applies one at a time and never cancels one that is in progress.
  The workflow's `if:` is not what protects the apply role, because a branch can change it:
  the protected environment is, see
  [step 1](#1-create-and-protect-the-production-environment).
- Each job runs only when its repository variables are set. Without them, the jobs are
  skipped and the pipeline stays green in a repository with no AWS account attached.
- No AWS keys are stored in GitHub. Both jobs exchange the GitHub OIDC token for a one-hour
  role session.
- CI sets `enable_cluster_creator_admin_permissions = false` and passes the cluster admins
  and read-only principals from repository variables. The admin access entry therefore stays
  fixed instead of following whichever identity applied last.
- On a public repository, the plan comment, the job summary and the logs are public as well,
  and they show the account ID, resource ARNs and the cluster endpoint. For a real account,
  use a private repository or remove the *Comment the plan* step.

### Applying the reviewed plan

The production reviewers approve a plan: the one in the summary of the same run's plan job,
made from the pushed commit. The apply job then applies that plan or nothing:

1. It plans the same commit again, this time holding the state lock (`-out=tfplan`).
2. It computes that plan's fingerprint and compares it with the plan job's. If they differ,
   it stops before applying anything, with "State or code changed since review".
3. It runs `terraform apply tfplan`. Terraform applies a saved plan without asking, and
   refuses it if the state changed after the plan was made.

**Why only a hash crosses the jobs.** The obvious design hands the reviewed plan file to the
apply job as an artifact. A saved plan holds the configuration and state values
unencrypted, sensitive ones included, and anyone with read access can download a
repository's artifacts, which for a public repository means any GitHub user. So the plan
file never leaves the plan job; only its fingerprint does, as a job output.

**The fingerprint** ([`scripts/plan-fingerprint.sh`](../scripts/plan-fingerprint.sh)) is the
SHA-256 of the plan's resource changes, as `terraform show -json` reports them: for every
resource that would be created, updated, replaced or deleted, its address, the actions, and
the values before and after, including which values stay unknown until apply. No-op entries
and data source reads are left out, because they change nothing, and keys are sorted, so
only content changes the fingerprint. Two plans with the same fingerprint make the same
changes to the same resources. Both jobs run the same script from the same commit, so they
cannot use different filters.

**A mismatch** means something changed between the review and the apply: another apply
changed the state (for example an older run of the workflow applied first), someone changed
the infrastructure outside Terraform, or a data source now returns a different value (see
[the trade-offs](#trade-offs-and-production-hardening)). Nothing was applied. Open the
workflow run and use **Re-run all jobs**: the plan job plans again, and the reviewers
approve the new plan. *Re-run failed jobs* re-runs only the apply job, which compares
against the old fingerprint and fails again.

### Verifying the deploy

A deploy is done when it works, not when Terraform returns. After the apply, the job writes
a kubeconfig for the cluster (`aws eks update-kubeconfig`, with the cluster name and region
from the Terraform outputs) and runs [`scripts/verify.sh`](../scripts/verify.sh), which
`make up` runs too. It waits up to five minutes each for:

- the Karpenter controller Deployment to roll out;
- every EC2NodeClass to be `Ready`: Karpenter resolved its AMI alias, subnets, security
  groups and instance profile (conditions `AMIsReady`, `SubnetsReady`,
  `SecurityGroupsReady`, `InstanceProfileReady`);
- every NodePool to be `Ready`, which needs a `Ready` EC2NodeClass.

If a check fails, the job fails and prints the status conditions of the controller, every
EC2NodeClass and every NodePool, with the usual cause of each. The apply role can read all
of them because it is a cluster admin: `CLUSTER_ADMIN_ARNS` must list it (the job's first
step checks that), which gives it an access entry with `AmazonEKSClusterAdminPolicy` on the
whole cluster.

### What the plan role exposes

The plan role trusts every pull request job of the repository, and every job on `main` that
references no environment (the push plan). Anyone with push access can change a workflow on
a branch, open a pull request and run their own code with the role's credentials; pull
requests from forks get no OIDC token. Code on `main` has passed review and the required
checks, so trusting `main` adds no one who could not already use the role from a pull
request. With those credentials the code can read:

- configuration across the whole account, through `ReadOnlyAccess`: IAM roles and
  policies, security groups, resource policies, cluster and instance settings;
- the Terraform state, which a plan must read;
- the Secrets in the cluster's `kube-system` namespace, Helm's release state among them,
  through the read-only access entry that the Helm provider needs during `plan`.

Explicit Denies remove the data reads a plan of this stack never needs: S3 objects outside
the state bucket, DynamoDB items (`GetItem`, `BatchGetItem`, `Query`, `Scan`), CloudWatch
log events, Live Tail and Logs Insights queries, Lambda function code (`lambda:GetFunction`),
Secrets Manager secret values, and every SSM parameter except AWS's public `/aws/service/*`
ones (the stack reads the system nodes' Bottlerocket release from one). Treat push access to
the repository as read access to everything above.

## Activating it

Do the steps in this order. The environment is protected before the roles exist, and the
workflows go to the root last, so that the first pipeline run finds the roles, the variables
and the cluster access already in place.

### 1. Create and protect the `production` environment

This step is mandatory, and it comes before the roles exist. Create the environment under
*Settings > Environments > New environment*, with the name `production`, and set:

- **Deployment branches and tags**: *Selected branches and tags*, with the single rule
  `main`. **Required.**
- **Required reviewers**: recommended. A person then reads the plan job's summary and
  approves each apply after the merge. Without reviewers the apply follows the plan job at
  once; it still applies only the plan in that summary, but nobody has read it.

Why it is required: the apply role trusts every job that runs in the `production`
environment, and GitHub's token for such a job (`sub = repo:<repo>:environment:production`)
names no branch. Anyone with push access could edit `deploy.yml` on a branch and point a job
at `environment: production`, and GitHub creates a missing environment on first use, without
protection. The deployment-branch rule is what stops such a job, and its
`AdministratorAccess`, before it gets a token; [step 3](#3-optional-pin-the-branch-in-aws-too)
makes AWS check the branch as well. Repository admins can bypass environment rules unless
*Allow administrators to bypass configured protection rules* is turned off.

The same with the GitHub CLI (add reviewers in the UI):

```bash
gh api --method PUT repos/<owner>/<repo>/environments/production --input - <<'EOF'
{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
EOF
gh api --method POST repos/<owner>/<repo>/environments/production/deployment-branch-policies \
  -f name=main -f type=branch
```

### 2. Create the CI roles with the bootstrap stack

Run this from the machine that ran `make bootstrap`. The bootstrap stack keeps local state,
so on any other machine it would try to create the bucket again.

`github_repository` must be the repository exactly as GitHub writes it into the token's
`sub` claim. Repositories created (or renamed or transferred) after 2026-07-15, and those
that opted in, use GitHub's immutable subject format, which adds the owner and repository
IDs: `<owner>@<owner-id>/<repo>@<repo-id>`. Older repositories use `<owner>/<repo>`. A
mismatch fails closed: the job's AWS login reports "Not authorized to perform
sts:AssumeRoleWithWebIdentity". This prints the immutable form:

```bash
gh api repos/<owner>/<repo> --jq '"\(.owner.login)@\(.owner.id)/\(.name)@\(.id)"'
```

```bash
cd terraform
terraform -chdir=bootstrap apply \
  -var enable_github_oidc=true \
  -var github_repository=<owner>@<owner-id>/<repo>@<repo-id>   # or <owner>/<repo>, see above
# The account already has a GitHub OIDC provider? Reuse it (AWS allows one per account):
#   -var github_oidc_provider_arn=arn:aws:iam::<account-id>:oidc-provider/token.actions.githubusercontent.com
terraform -chdir=bootstrap output
```

This creates two roles (`<repo>` stands for the `github_repository` value):

| Role                         | Trusted `sub` claims                                                                                    | Permissions                                                         |
| ---------------------------- | ------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------- |
| `<name_prefix>-github-plan`  | `repo:<repo>:pull_request` (pull requests), `repo:<repo>:ref:refs/heads/main` (the push plan on `main`) | `ReadOnlyAccess` minus data reads, reading and decrypting the state |
| `<name_prefix>-github-apply` | `repo:<repo>:environment:production`                                                                    | `AdministratorAccess` (POC trade-off, see below)                    |

Each subject is an exact match (`StringEquals`) in its own statement of the trust policy.
The push plan's job references no environment, so GitHub's token names the branch:
`repo:<repo>:ref:refs/heads/main`. If you applied the bootstrap stack before the push plan
existed, re-apply it with the same variables: it adds that subject to the plan role.
Otherwise the push plan cannot log in to AWS, and nothing is applied (it fails closed).
The apply job needs the plan job, so applies need `AWS_PLAN_ROLE_ARN` (step 5) as well.

The plan role cannot write to the state bucket or encrypt with the state key, because the
plan job runs with `-lock=false`. `ReadOnlyAccess` alone would let it read every object in
every bucket of the account, so an explicit Deny with `NotResource` limits `s3:GetObject`
and `s3:GetObjectVersion` to the state bucket's objects. Further Denies remove the other
data reads, see [What the plan role exposes](#what-the-plan-role-exposes).

### 3. Optional: pin the branch in AWS too

With GitHub's default claims, only the environment rule from step 1 keeps other branches
away from the apply role. For a second, independent check, make GitHub add the ref to the
`sub` claim: set the repository's subject template once (this needs admin rights on the
repository), then re-apply the bootstrap stack with `github_oidc_sub_includes_ref = true`.

```bash
gh api --method PUT repos/<owner>/<repo>/actions/oidc/customization/sub --input - <<'EOF'
{"use_default": false, "include_claim_keys": ["repo", "context", "ref"]}
EOF
gh api repos/<owner>/<repo>/actions/oidc/customization/sub   # shows the template in use

terraform -chdir=bootstrap apply \
  -var enable_github_oidc=true \
  -var github_repository=<same value as in step 2> \
  -var github_oidc_sub_includes_ref=true
```

The roles then trust these subjects:

| Role                         | Trusted `sub` claims                                                      |
| ---------------------------- | ------------------------------------------------------------------------- |
| `<name_prefix>-github-plan`  | `repo:<repo>:pull_request:ref:refs/pull/*/merge` (`StringLike`, any PR)   |
|                              | `repo:<repo>:ref:refs/heads/main:ref:refs/heads/main` (`StringEquals`)    |
| `<name_prefix>-github-apply` | `repo:<repo>:environment:production:ref:refs/heads/main` (`StringEquals`) |

How these are built, from GitHub's
[OIDC reference](https://docs.github.com/en/actions/reference/security/oidc): with a custom
template, the claim is the listed keys in order, each as `key:value`, except `context`,
which GitHub defines as "the part that follows the repository in the default `sub`
format". That part is `pull_request` for a pull request job, `environment:production` for
a job in the environment, and `ref:refs/heads/main` for the push plan, whose default claim
is `repo:<repo>:ref:refs/heads/main`. The `ref` key then appends the job's git ref. The
reference has worked examples for `context` with an environment, not for a push job, so
the push subject repeating `ref:refs/heads/main` follows from that definition rather than
from a published example. If the push plan's AWS login fails after this step, compare the
subject above with the token's actual `sub` claim, which a step in the plan job can print
(the claim is not secret; the token is, and is not printed):

```yaml
- uses: actions/github-script@3a2844b7e9c422d3c10d287c895573f7108da1b3 # v9.0.0
  with:
    script: |
      const token = await core.getIDToken('sts.amazonaws.com');
      core.info(JSON.parse(Buffer.from(token.split('.')[1], 'base64url')).sub);
```

A job in `production` on any other branch now gets a token that AWS rejects, even if the
environment rule were missing or bypassed. Keep the step 1 rule anyway. The template applies
to every workflow in the repository, so update any other AWS trust policy that expects the
default format. Between the two commands, CI cannot log in to AWS (it fails closed). To
undo, send `{"use_default": true}` and re-apply without the variable.

### 4. Give the CI roles access to an existing cluster

Skip this step if the cluster does not exist yet. In that case the pipeline creates it, and
the roles get their access entries in the same apply.

The CI roles reach the cluster only through access entries, and an access entry is created
by an apply. Without one, the first CI plan cannot read the Helm releases, and the first CI
apply fails before it can add its own entry. The plan role's entry is
`AmazonEKSAdminViewPolicy` scoped to the `kube-system` namespace, where the Helm release
secrets live; it sees nothing in other namespaces. Add the entries with one local apply,
keeping your creator permissions:

```bash
terraform apply \
  -var 'cluster_admin_principal_arns=["arn:aws:iam::<account-id>:role/<name_prefix>-github-apply"]' \
  -var 'cluster_readonly_principal_arns=["arn:aws:iam::<account-id>:role/<name_prefix>-github-plan"]'
```

### 5. Set the repository variables

Set these under *Settings > Secrets and variables > Actions > Variables*. They are
variables, not secrets, because none of them is sensitive. The names match the header of
`deploy.yml`.

| Variable                | Value                                                                                         |
| ----------------------- | --------------------------------------------------------------------------------------------- |
| `AWS_REGION`            | region of the stack and the state bucket, e.g. `us-east-1`                                    |
| `AWS_PLAN_ROLE_ARN`     | bootstrap output `github_plan_role_arn`                                                       |
| `AWS_APPLY_ROLE_ARN`    | bootstrap output `github_apply_role_arn`                                                      |
| `TF_STATE_BUCKET`       | bootstrap output `state_bucket_name`                                                          |
| `TF_STATE_KMS_KEY_ID`   | bootstrap output `state_kms_key_arn`                                                          |
| `TF_STATE_KEY`          | optional; defaults to `eks-karpenter-poc/terraform.tfstate`                                   |
| `CLUSTER_ADMIN_ARNS`    | JSON list. **Must include the apply role**, plus the IAM role or user ARN of each human admin |
| `CLUSTER_READONLY_ARNS` | JSON list. **Must include the plan role**. Read-only in `kube-system` only                    |

With the GitHub CLI:

```bash
gh variable set AWS_REGION            --body us-east-1
gh variable set AWS_PLAN_ROLE_ARN     --body "$(terraform -chdir=bootstrap output -raw github_plan_role_arn)"
gh variable set AWS_APPLY_ROLE_ARN    --body "$(terraform -chdir=bootstrap output -raw github_apply_role_arn)"
gh variable set TF_STATE_BUCKET       --body "$(terraform -chdir=bootstrap output -raw state_bucket_name)"
gh variable set TF_STATE_KMS_KEY_ID   --body "$(terraform -chdir=bootstrap output -raw state_kms_key_arn)"
gh variable set CLUSTER_ADMIN_ARNS    --body '["arn:aws:iam::<account-id>:role/<name_prefix>-github-apply", "arn:aws:iam::<account-id>:role/<your-admin-role>"]'
gh variable set CLUSTER_READONLY_ARNS --body '["arn:aws:iam::<account-id>:role/<name_prefix>-github-plan"]'
```

Use IAM role ARNs (`arn:aws:iam::<account>:role/<name>`), not the assumed-role session ARNs
that `aws sts get-caller-identity` prints for SSO users. The variable validation rejects
session ARNs. Both jobs fail early with a clear error if a CI role is missing from its list.
Without an access entry, the apply role would lock itself out of the cluster, and the plan
role could not read the Helm release state.

### 6. Move the workflows to the repository root and require their checks

```bash
git mv terraform/.github .github
```

Nothing else changes: the workflows are written for the root, and both the script tests and
the actionlint job find them in either place.

Open a pull request with this change: CI runs, and deploy posts a plan. **Before you merge
it, protect `main`.** This step is mandatory. Under *Settings > Rules > Rulesets* (or branch
protection), for `main`:

- require a pull request before merging;
- require these status checks, with branches up to date before merging: the CI jobs
  `Terraform fmt, validate, test`, `TFLint`, `Checkov`,
  `Node-pool chart and Kubernetes manifests`, `Shell scripts and Makefile`, `actionlint`
  and `Secret scan (full history)`, and deploy's `Plan`;
- block force pushes and deletions.

Set it while the pull request is open, because GitHub suggests the names of checks that have
run recently. Merging the pull request then starts the first push plan and, once a reviewer
approves it, the first apply.

Why it is mandatory: the deploy workflow does not wait for CI, and its apply follows the plan
of the push, not the plan comment on the pull request. It runs on every push to `main` that
changes the infrastructure. Without required checks, a commit that failed CI, or a direct
push that no pull request ever planned, goes straight to the push plan and the apply, and
the environment's reviewers, reading that plan, are the only gate.

Both workflows filter pull requests by path, and GitHub reports nothing for a workflow its
filter skipped. A required check from it then stays pending, so a pull request that
changes only files outside `terraform/` and `.github/workflows/` (only `architecture/`, for
example) cannot merge. If such pull requests are common, remove the `paths` filters from the
`pull_request` triggers.

### After the hand-over

The first CI apply turns creator permissions off. If you listed yourself in
`CLUSTER_ADMIN_ARNS`, it replaces your creator access entry with an explicit one. Terraform
deletes the old entry and creates the new one in no fixed order, so that apply can fail once
with "already in use" for your principal. Re-run it if that happens.

From then on, CI owns the stack. A local `terraform apply` with the quick-start defaults
would turn creator permissions back on. If you must apply locally, set the same three
variables in `terraform.tfvars`: `enable_cluster_creator_admin_permissions = false` and both
ARN lists.

## Trade-offs and production hardening

- **The apply role has `AdministratorAccess`.** It creates VPC, EKS, IAM, KMS, SQS and
  EventBridge resources. A production role would be scoped to those services, and a
  permissions boundary would cap the IAM roles it creates. That is also why the environment
  protection in step 1 is mandatory.
- **The plan role has `ReadOnlyAccess`.** Data reads are denied, but it still reads
  configuration across the whole account, and anyone with push access can use it (see
  [What the plan role exposes](#what-the-plan-role-exposes)). A production plan role would
  get a read policy scoped to the services the stack uses.
- **Reviewers approve a plan; only its fingerprint crosses jobs.** The production reviewers
  approve the push plan in the plan job's summary, and the apply job applies a plan with the
  same fingerprint or nothing (see [Applying the reviewed plan](#applying-the-reviewed-plan)).
  The push plan can differ from the PR comment when `main`, the infrastructure or a data
  source changed in between; what reviewers approve is the push plan, made from the merged
  commit. The stack pins what would otherwise move on its own: the system node group runs
  the Bottlerocket release set by `bottlerocket_version`, and each add-on runs the version
  EKS marks as the default for the Kubernetes version, or the build pinned in
  `addon_versions` (see [design-decisions.md](design-decisions.md)). What can still change
  without a commit is AWS moving an add-on's default within a Kubernetes version. Such a
  change shows in the push plan before
  anyone approves it; if it appears only after the review, the fingerprints differ and
  nothing is applied. The apply job plans a second time rather than reuse the reviewed plan
  file, because handing that file over means an artifact that holds unencrypted state and
  configuration values, downloadable by any GitHub user on a public repository. With a
  private repository, or an encrypted artifact, the apply could run the reviewed file itself
  and skip the second plan.
- **One environment.** Multi-account promotion (dev, staging, prod) with per-account roles
  is described in [production-path.md](production-path.md).
