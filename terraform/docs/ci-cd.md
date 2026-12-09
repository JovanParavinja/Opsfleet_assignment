# CI/CD

Two GitHub Actions workflows live in
[`terraform/.github/workflows/`](../.github/workflows/):

- [`ci.yml`](../.github/workflows/ci.yml) runs every check and needs no cloud credentials.
- [`deploy.yml`](../.github/workflows/deploy.yml) plans on pull requests and applies on
  pushes to `main`, using AWS credentials obtained through OIDC.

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

| Job                                      | Checks                                                                                                                         |
| ---------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| Terraform fmt, validate, test            | `terraform fmt -check`, then `init -backend=false`, `validate` and `test` (mocked providers) for the root and bootstrap stacks |
| TFLint                                   | tflint with the AWS ruleset, recursive, including the registry modules                                                         |
| Checkov                                  | Terraform and the rendered node-pool chart and examples; SARIF uploaded to code scanning (non-blocking, see below)             |
| Node-pool chart and Kubernetes manifests | `helm lint --strict`, helm-unittest, then `scripts/validate-manifests.sh` on kind against the real Karpenter CRDs              |
| Shell scripts and Makefile               | shellcheck, and `scripts/tests/run.sh` (teardown order, Makefile steps, workflow properties; all tools stubbed)                |
| actionlint                               | the workflow files                                                                                                             |
| Secret scan                              | gitleaks over the full git history                                                                                             |

Checkov's findings fail the job in the scan step. The SARIF upload only feeds the Security
tab and runs with `continue-on-error`, because a private repository without GitHub Code
Security rejects it; the job has `actions: read`, which the upload needs in private
repositories.

`make ci` runs the same checks locally, except actionlint; see [local-testing.md](local-testing.md).

## What deploy does (`deploy.yml`)

- **Plan** runs on pull requests from branches of the same repository. Pull requests from
  forks get no OIDC token and are skipped. The job assumes the plan role and runs
  `terraform plan -lock=false`: a plan writes nothing, so it takes no state lock, and the
  plan role needs no write access to the state bucket. It writes the plan to the job
  summary and posts it as a single PR comment, which later runs update instead of adding
  new comments.
- **Apply** runs on pushes to `main` that change what the root stack is built from, in the
  `production` GitHub environment, and runs `terraform apply -auto-approve` with the state
  lock. Pushes that change only docs, tests, examples, scripts, local tooling, the bootstrap
  stack or `ci.yml` do not start it (the push path filters in `deploy.yml`). The apply plans
  again and applies that new plan: the environment's reviewers approve a commit, not the
  plan in the PR comment, see [the trade-offs](#trade-offs-and-production-hardening). A
  `terraform-apply` concurrency group runs applies one at a time and never cancels one that
  is in progress. The workflow's `if:` is not what protects the apply role, because a branch
  can change it: the protected environment is, see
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

### What the plan role exposes

The plan role trusts every pull request job of the repository. Anyone with push access can
change a workflow on a branch, open a pull request and run their own code with the role's
credentials; pull requests from forks get no OIDC token. With those credentials the code can
read:

- configuration across the whole account, through `ReadOnlyAccess`: IAM roles and
  policies, security groups, resource policies, cluster and instance settings;
- the Terraform state, which a plan must read;
- the Secrets in the cluster's `kube-system` namespace, Helm's release state among them,
  through the read-only access entry that the Helm provider needs during `plan`.

Explicit Denies remove the data reads a plan of this stack never needs: S3 objects outside
the state bucket, DynamoDB items (`GetItem`, `BatchGetItem`, `Query`, `Scan`), CloudWatch
log events, Live Tail and Logs Insights queries, Lambda function code (`lambda:GetFunction`),
Secrets Manager secret values, and every SSM parameter except AWS's public `/aws/service/*`
ones (the EKS module reads the latest Bottlerocket release from one). Treat push access to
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
- **Required reviewers**: recommended. A person then approves each apply after the merge;
  the workflow is the same either way.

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

| Role                         | Trusted `sub` claim                  | Permissions                                                                                      |
| ---------------------------- | ------------------------------------ | ------------------------------------------------------------------------------------------------ |
| `<name_prefix>-github-plan`  | `repo:<repo>:pull_request`           | `ReadOnlyAccess` minus data reads, reading and decrypting the state                              |
| `<name_prefix>-github-apply` | `repo:<repo>:environment:production` | `AdministratorAccess` (POC trade-off, see below)                                                 |

The plan role cannot write to the state bucket or encrypt with the state key, because plans
run with `-lock=false`. `ReadOnlyAccess` alone would let it read every object in every
bucket of the account, so an explicit Deny with `NotResource` limits `s3:GetObject` and
`s3:GetObjectVersion` to the state bucket's objects. Further Denies remove the other data
reads, see [What the plan role exposes](#what-the-plan-role-exposes).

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

| Role                         | Trusted `sub` claim                                                       |
| ---------------------------- | ------------------------------------------------------------------------- |
| `<name_prefix>-github-plan`  | `repo:<repo>:pull_request:ref:refs/pull/*/merge` (`StringLike`, any PR)   |
| `<name_prefix>-github-apply` | `repo:<repo>:environment:production:ref:refs/heads/main` (`StringEquals`) |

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
run recently. Merging the pull request then triggers the first apply.

Why it is mandatory: the apply job neither waits for CI nor looks at the plan comment. It runs
on every push to `main` that changes the infrastructure. Without required checks, a commit
that failed CI, or a direct push that never had a plan, goes straight to the apply, and the
environment's reviewers, who approve a commit and not a plan, are the only gate.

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
- **The apply re-plans; reviewers approve a commit, not a plan.** The apply job runs
  `terraform apply -auto-approve`, which plans again against the live state and applies that
  plan without showing it to anyone first. It can differ from the PR comment when `main`, the
  infrastructure or a data source changed in between. Two data sources change on their own:
  the system node group follows the latest Bottlerocket release for the cluster version
  (`use_latest_ami_release_version`, the EKS module default), and the add-ons follow the
  newest add-on version (`most_recent`, also the default). Any apply, even for an unrelated
  change, therefore rolls the two system nodes when a new AMI release is out, and updates an
  add-on when a new version is published. Required checks on `main` (step 6) keep commits
  that failed CI or never had a plan away from the apply. The next step is to apply exactly
  the reviewed plan: the plan job saves `tfplan` as an artifact, and the apply job downloads
  it and runs `terraform apply tfplan`, which refuses a plan whose state has changed since.
  A saved plan holds configuration and state values unencrypted, sensitive ones included,
  and anyone with read access can download a repository's artifacts, which for a public
  repository means any GitHub user. That step therefore needs a private repository or an
  encrypted artifact.
- **One environment.** Multi-account promotion (dev, staging, prod) with per-account roles
  is described in [production-path.md](production-path.md).
