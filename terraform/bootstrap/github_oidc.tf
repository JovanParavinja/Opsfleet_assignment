# Opt-in GitHub Actions identities (enable_github_oidc = true). Off by default so
# that a reviewer's quick start never creates CI roles trusted by this public
# repository, and never collides with an OIDC provider the account already has.

locals {
  github_oidc_host = "token.actions.githubusercontent.com"

  create_github_oidc_provider = var.enable_github_oidc && var.github_oidc_provider_arn == null
  github_oidc_provider_arn    = local.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : var.github_oidc_provider_arn

  # The `sub` claims each role trusts, one statement each. Plan: pull requests
  # (the plan reviewed on the PR) and jobs on main that reference no
  # environment (deploy.yml plans the push to main; the apply must reproduce
  # that plan). Apply: jobs in the GitHub environment.
  #
  # GitHub's default claim for an environment job names no branch, so AWS
  # cannot tell main from any other branch: the environment's deployment-branch
  # rule (main only) is what keeps other branches out, and docs/ci-cd.md makes
  # it mandatory. With github_oidc_sub_includes_ref the repository's sub
  # template is ["repo", "context", "ref"]: "context" is the part of the default
  # claim after the repository (pull_request, ref:refs/heads/main,
  # environment:production) and the ref follows it, so the apply role then
  # trusts only jobs on main. Pull request numbers vary, so the pull request
  # subject then needs a wildcard.
  github_ref_suffix = {
    pull_request = var.github_oidc_sub_includes_ref ? ":ref:refs/pull/*/merge" : ""
    main         = var.github_oidc_sub_includes_ref ? ":ref:refs/heads/main" : ""
  }
  github_role_subjects = var.enable_github_oidc ? {
    plan = [
      { sid = "GitHubActionsOIDCPullRequest", sub = "repo:${var.github_repository}:pull_request${local.github_ref_suffix.pull_request}" },
      { sid = "GitHubActionsOIDCPushToMain", sub = "repo:${var.github_repository}:ref:refs/heads/main${local.github_ref_suffix.main}" },
    ]
    apply = [
      { sid = "GitHubActionsOIDC", sub = "repo:${var.github_repository}:environment:${var.github_environment}${local.github_ref_suffix.main}" },
    ]
  } : {}

  github_trust_policies = {
    for role, subjects in local.github_role_subjects : role => jsonencode({
      Version = "2012-10-17"
      Statement = [
        for subject in subjects : {
          Sid       = subject.sid
          Effect    = "Allow"
          Principal = { Federated = local.github_oidc_provider_arn }
          Action    = "sts:AssumeRoleWithWebIdentity"
          # Exact subjects use StringEquals; only a wildcard needs StringLike.
          # Both operators in one statement would have to match together, so
          # each subject gets its own statement.
          Condition = strcontains(subject.sub, "*") ? {
            StringEquals = { "${local.github_oidc_host}:aud" = "sts.amazonaws.com" }
            StringLike   = { "${local.github_oidc_host}:sub" = subject.sub }
            } : {
            StringEquals = {
              "${local.github_oidc_host}:aud" = "sts.amazonaws.com"
              "${local.github_oidc_host}:sub" = subject.sub
            }
          }
        }
      ]
    })
  }
}

# No thumbprint_list: IAM validates GitHub's certificate against its own trust store.
resource "aws_iam_openid_connect_provider" "github" {
  count = local.create_github_oidc_provider ? 1 : 0

  url            = "https://${local.github_oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
}

################################################################################
# Plan role: pull requests and pushes to main, read-only plus reading the state
################################################################################

resource "aws_iam_role" "github_plan" {
  count = var.enable_github_oidc ? 1 : 0

  name               = "${var.name_prefix}-github-plan"
  description        = "terraform plan for pull requests and pushes to main in ${var.github_repository}"
  assume_role_policy = local.github_trust_policies["plan"]
}

resource "aws_iam_role_policy_attachment" "github_plan_read_only" {
  count = var.enable_github_oidc ? 1 : 0

  role       = aws_iam_role.github_plan[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/ReadOnlyAccess"
}

# The plan job runs with -lock=false (deploy.yml), so the plan role only reads
# the state: no lock-file writes and no encryption with the state key.
# ReadOnlyAccess also reads data, not only configuration: every object in every
# bucket, DynamoDB items, log events, Lambda code, SSM parameters. Planning this
# stack needs none of that, so explicit Denies remove those reads (they also
# hold if AWS widens ReadOnlyAccess later). Anyone who can push a branch can run
# code as this role (docs/ci-cd.md), so what it can read matters.
resource "aws_iam_role_policy" "github_plan_state" {
  count = var.enable_github_oidc ? 1 : 0

  name = "terraform-state"
  role = aws_iam_role.github_plan[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListStateBucket"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.state.arn
      },
      {
        Sid      = "ReadState"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.state.arn}/*"
      },
      {
        Sid      = "DecryptState"
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = aws_kms_key.state.arn
      },
      {
        Sid         = "DenyObjectReadsOutsideStateBucket"
        Effect      = "Deny"
        Action      = ["s3:GetObject", "s3:GetObjectVersion"]
        NotResource = ["${aws_s3_bucket.state.arn}/*"]
      },
      {
        Sid    = "DenyDataReads"
        Effect = "Deny"
        Action = [
          "dynamodb:BatchGetItem",
          "dynamodb:GetItem",
          "dynamodb:Query",
          "dynamodb:Scan",
          "lambda:GetFunction", # returns a download link for the function code
          "logs:FilterLogEvents",
          "logs:GetLogEvents",
          "logs:GetLogRecord",
          "logs:StartLiveTail",
          "logs:StartQuery",
          "secretsmanager:GetSecretValue",
        ]
        Resource = "*"
      },
      # The stack reads the system node group's pinned Bottlerocket release
      # from a public parameter (/aws/service/bottlerocket/...).
      # Public parameter ARNs carry no account ID.
      {
        Sid         = "DenyParameterReadsOutsidePublicAwsParameters"
        Effect      = "Deny"
        Action      = "ssm:GetParameter*"
        NotResource = ["arn:${local.partition}:ssm:*::parameter/aws/service/*"]
      },
    ]
  })
}

################################################################################
# Apply role: jobs in the GitHub environment. GitHub limits the environment to
# main (deployment-branch rule); with github_oidc_sub_includes_ref the trust
# policy also requires refs/heads/main.
################################################################################

resource "aws_iam_role" "github_apply" {
  count = var.enable_github_oidc ? 1 : 0

  name               = "${var.name_prefix}-github-apply"
  description        = "terraform apply from the ${var.github_environment} environment of ${var.github_repository}"
  assume_role_policy = local.github_trust_policies["apply"]
}

# POC trade-off: the apply role creates VPC, EKS, IAM, KMS, SQS and EventBridge
# resources, so it gets AdministratorAccess. A production setup would scope it to
# those services and add a permissions boundary on the IAM roles it creates.
resource "aws_iam_role_policy_attachment" "github_apply_admin" {
  count = var.enable_github_oidc ? 1 : 0

  role       = aws_iam_role.github_apply[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AdministratorAccess"
}
