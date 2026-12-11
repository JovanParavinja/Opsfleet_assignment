# Unit tests for the bootstrap stack. Mock providers only: nothing reaches AWS and
# the mocked `local` provider keeps backend.hcl from being written to disk.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "local" {}

run "default_creates_only_state_bucket" {
  assert {
    condition     = aws_s3_bucket.state.bucket == "eks-karpenter-poc-tfstate-123456789012-us-east-1"
    error_message = "State bucket name must be <name_prefix>-tfstate-<account_id>-<region>."
  }

  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 0 && length(aws_iam_role.github_plan) == 0 && length(aws_iam_role.github_apply) == 0
    error_message = "GitHub OIDC provider and CI roles must be opt-in."
  }

  assert {
    condition     = output.github_plan_role_arn == null && output.github_apply_role_arn == null
    error_message = "No CI role ARNs may be output by default."
  }
}

run "public_access_fully_blocked" {
  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.state.block_public_acls,
      aws_s3_bucket_public_access_block.state.block_public_policy,
      aws_s3_bucket_public_access_block.state.ignore_public_acls,
      aws_s3_bucket_public_access_block.state.restrict_public_buckets,
    ])
    error_message = "All four S3 public access block settings must be enabled."
  }
}

run "bucket_policy_denies_insecure_transport" {
  assert {
    condition     = strcontains(aws_s3_bucket_policy.state.policy, "aws:SecureTransport")
    error_message = "Bucket policy must reference aws:SecureTransport."
  }

  assert {
    condition     = jsondecode(aws_s3_bucket_policy.state.policy).Statement[0].Effect == "Deny"
    error_message = "First bucket policy statement must deny non-TLS access."
  }

  assert {
    condition     = jsondecode(aws_s3_bucket_policy.state.policy).Statement[0].Condition.Bool["aws:SecureTransport"] == "false"
    error_message = "TLS-only statement must match requests where aws:SecureTransport is false."
  }
}

run "backend_file_uses_native_locking" {
  assert {
    condition     = strcontains(local_file.backend_config.content, "use_lockfile = true")
    error_message = "backend.hcl must enable S3 native locking."
  }

  assert {
    condition     = strcontains(local_file.backend_config.content, aws_s3_bucket.state.bucket)
    error_message = "backend.hcl must point at the state bucket."
  }

  assert {
    condition     = strcontains(local_file.backend_config.content, aws_kms_key.state.arn)
    error_message = "backend.hcl must set kms_key_id, otherwise encrypt = true falls back to SSE-S3."
  }
}

run "oidc_requires_repository" {
  command = plan

  variables {
    enable_github_oidc = true
  }

  expect_failures = [var.github_repository]
}

run "oidc_enabled_creates_provider_and_scoped_roles" {
  variables {
    enable_github_oidc = true
    github_repository  = "JovanParavinja/Opsfleet_assignment"
  }

  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 1
    error_message = "GitHub OIDC provider must be created when none is supplied."
  }

  # Pull requests plan for review; the push to main plans again for the
  # production approval (deploy.yml). Nothing else may assume the plan role.
  assert {
    condition = toset([
      for s in jsondecode(aws_iam_role.github_plan[0].assume_role_policy).Statement :
      s.Condition.StringEquals["token.actions.githubusercontent.com:sub"]
      ]) == toset([
      "repo:JovanParavinja/Opsfleet_assignment:pull_request",
      "repo:JovanParavinja/Opsfleet_assignment:ref:refs/heads/main",
    ])
    error_message = "Plan role must trust exactly the repository's pull_request tokens and its jobs on refs/heads/main."
  }

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role.github_plan[0].assume_role_policy).Statement :
      s.Condition.StringEquals["token.actions.githubusercontent.com:aud"] == "sts.amazonaws.com" &&
      s.Action == "sts:AssumeRoleWithWebIdentity" &&
      s.Principal.Federated == aws_iam_openid_connect_provider.github[0].arn
    ])
    error_message = "Every plan role statement must pin the sts.amazonaws.com audience and federate only through the GitHub OIDC provider."
  }

  # The push subject adds a way in; the apply role's trust must not change.
  assert {
    condition = jsondecode(aws_iam_role.github_apply[0].assume_role_policy) == {
      Version = "2012-10-17"
      Statement = [{
        Sid       = "GitHubActionsOIDC"
        Effect    = "Allow"
        Principal = { Federated = aws_iam_openid_connect_provider.github[0].arn }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:sub" = "repo:JovanParavinja/Opsfleet_assignment:environment:production"
          }
        }
      }]
    }
    error_message = "Apply role must trust only the production environment of the repository, in a single exact-match statement."
  }

  assert {
    condition = alltrue([
      for role in [aws_iam_role.github_plan[0], aws_iam_role.github_apply[0]] : alltrue([
        for s in jsondecode(role.assume_role_policy).Statement : keys(s.Condition) == ["StringEquals"]
      ])
    ])
    error_message = "With GitHub's default sub claims both roles must match every subject exactly (StringEquals, no wildcards)."
  }
}

# Opt-in: the repository's OIDC sub template adds the ref ("repo", "context",
# "ref"), so the apply role trusts only environment jobs that run on main.
run "oidc_sub_includes_ref_pins_apply_to_main" {
  variables {
    enable_github_oidc           = true
    github_repository            = "JovanParavinja/Opsfleet_assignment"
    github_oidc_sub_includes_ref = true
  }

  assert {
    condition     = jsondecode(aws_iam_role.github_apply[0].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:JovanParavinja/Opsfleet_assignment:environment:production:ref:refs/heads/main"
    error_message = "Apply role must trust only production-environment jobs on refs/heads/main."
  }

  assert {
    condition     = !contains(keys(jsondecode(aws_iam_role.github_apply[0].assume_role_policy).Statement[0].Condition), "StringLike")
    error_message = "The apply role's subject must be an exact match, never a wildcard."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role.github_plan[0].assume_role_policy).Statement :
      try(s.Condition.StringLike["token.actions.githubusercontent.com:sub"], null) == "repo:JovanParavinja/Opsfleet_assignment:pull_request:ref:refs/pull/*/merge" &&
      !contains(keys(s.Condition.StringEquals), "token.actions.githubusercontent.com:sub")
    ])
    error_message = "With the ref in the sub claim, the plan role must match pull_request tokens of any pull request number (StringLike only, not also an exact match)."
  }

  # A push job without an environment: context is "ref:refs/heads/main" (the
  # part of the default subject after the repository), then the ref claim.
  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role.github_plan[0].assume_role_policy).Statement :
      try(s.Condition.StringEquals["token.actions.githubusercontent.com:sub"], null) == "repo:JovanParavinja/Opsfleet_assignment:ref:refs/heads/main:ref:refs/heads/main" &&
      !can(s.Condition.StringLike)
    ])
    error_message = "With the ref in the sub claim, the plan role must trust jobs on main by an exact match (StringEquals)."
  }

  assert {
    condition     = length(jsondecode(aws_iam_role.github_plan[0].assume_role_policy).Statement) == 2
    error_message = "The plan role must trust pull requests and main, nothing else."
  }

  assert {
    condition = alltrue([
      for role in [aws_iam_role.github_plan[0], aws_iam_role.github_apply[0]] : alltrue([
        for s in jsondecode(role.assume_role_policy).Statement :
        s.Condition.StringEquals["token.actions.githubusercontent.com:aud"] == "sts.amazonaws.com"
      ])
    ])
    error_message = "Every statement of both trust policies must still pin the sts.amazonaws.com audience."
  }
}

# Repositories created after 2026-07-15 get immutable sub claims that carry the
# owner and repository IDs: repo:OWNER@OWNER-ID/REPO@REPO-ID:...
run "oidc_accepts_immutable_repository_subject" {
  variables {
    enable_github_oidc = true
    github_repository  = "octo-org@123456/octo-repo@456789"
  }

  assert {
    condition     = jsondecode(aws_iam_role.github_apply[0].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:octo-org@123456/octo-repo@456789:environment:production"
    error_message = "The apply role must trust the immutable subject as given."
  }

  assert {
    condition = toset([
      for s in jsondecode(aws_iam_role.github_plan[0].assume_role_policy).Statement :
      s.Condition.StringEquals["token.actions.githubusercontent.com:sub"]
      ]) == toset([
      "repo:octo-org@123456/octo-repo@456789:pull_request",
      "repo:octo-org@123456/octo-repo@456789:ref:refs/heads/main",
    ])
    error_message = "The plan role must trust the immutable subject as given, for pull requests and for main."
  }
}

run "oidc_immutable_subject_with_ref" {
  variables {
    enable_github_oidc           = true
    github_repository            = "octo-org@123456/octo-repo@456789"
    github_oidc_sub_includes_ref = true
  }

  assert {
    condition = toset(flatten([
      for s in jsondecode(aws_iam_role.github_plan[0].assume_role_policy).Statement : [
        for match in ["StringEquals", "StringLike"] :
        s.Condition[match]["token.actions.githubusercontent.com:sub"]
        if can(s.Condition[match]["token.actions.githubusercontent.com:sub"])
      ]
      ])) == toset([
      "repo:octo-org@123456/octo-repo@456789:pull_request:ref:refs/pull/*/merge",
      "repo:octo-org@123456/octo-repo@456789:ref:refs/heads/main:ref:refs/heads/main",
    ])
    error_message = "With the ref in the sub claim, the plan role must trust the immutable subject's pull requests and main."
  }

  assert {
    condition     = jsondecode(aws_iam_role.github_apply[0].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:octo-org@123456/octo-repo@456789:environment:production:ref:refs/heads/main"
    error_message = "The apply role must trust the immutable subject's production environment on main."
  }
}

run "oidc_rejects_wildcards_in_repository" {
  command = plan

  variables {
    enable_github_oidc = true
    github_repository  = "octo-org/*"
  }

  expect_failures = [var.github_repository]
}

# Plans run with -lock=false, so the plan role reads the state and nothing else:
# no lock-file writes and no encryption with the state key.
run "plan_role_reads_state_only" {
  variables {
    enable_github_oidc = true
    github_repository  = "o/r"
  }

  assert {
    condition = length(setintersection(
      toset(flatten([for s in jsondecode(aws_iam_role_policy.github_plan_state[0].policy).Statement : s.Action if s.Effect == "Allow"])),
      toset(["s3:PutObject", "s3:DeleteObject", "kms:Encrypt", "kms:GenerateDataKey"]),
    )) == 0
    error_message = "The plan role must not write to the state bucket or encrypt with the state key."
  }

  assert {
    condition = length(setsubtract(
      toset(["s3:ListBucket", "s3:GetObject", "kms:Decrypt"]),
      toset(flatten([for s in jsondecode(aws_iam_role_policy.github_plan_state[0].policy).Statement : s.Action if s.Effect == "Allow"])),
    )) == 0
    error_message = "The plan role must list the bucket, read the state and decrypt it."
  }
}

# ReadOnlyAccess allows s3:GetObject on every bucket in the account; the plan
# role may read objects from the state bucket only.
run "plan_role_cannot_read_other_s3_objects" {
  variables {
    enable_github_oidc = true
    github_repository  = "o/r"
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.github_plan_state[0].policy).Statement :
      s.Effect == "Deny" &&
      length(setsubtract(toset(["s3:GetObject", "s3:GetObjectVersion"]), toset(flatten([s.Action])))) == 0 &&
      try(s.NotResource, null) == ["arn:aws:s3:::eks-karpenter-poc-tfstate-123456789012-us-east-1/*"] &&
      !can(s.Resource)
    ])
    error_message = "The plan role needs an explicit Deny on s3:GetObject and s3:GetObjectVersion for every object outside the state bucket (NotResource)."
  }
}

# ReadOnlyAccess also reads data, not only configuration. Planning this stack
# needs none of these reads; the only SSM parameter it reads is a public
# /aws/service/ one (the pinned Bottlerocket release for the system nodes).
run "plan_role_cannot_read_data" {
  variables {
    enable_github_oidc = true
    github_repository  = "o/r"
  }

  assert {
    condition = length(setsubtract(
      toset([
        "dynamodb:GetItem", "dynamodb:BatchGetItem", "dynamodb:Query", "dynamodb:Scan",
        "logs:GetLogEvents", "logs:FilterLogEvents", "logs:StartQuery", "logs:GetLogRecord",
        "lambda:GetFunction", "secretsmanager:GetSecretValue",
      ]),
      toset(flatten([
        for s in jsondecode(aws_iam_role_policy.github_plan_state[0].policy).Statement :
        s.Action if s.Effect == "Deny" && try(s.Resource, null) == "*"
      ])),
    )) == 0
    error_message = "The plan role must be denied DynamoDB item reads, log event reads and queries, Lambda code and secret values on every resource."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.github_plan_state[0].policy).Statement :
      s.Effect == "Deny" &&
      contains(flatten([s.Action]), "ssm:GetParameter*") &&
      try(s.NotResource, null) == ["arn:aws:ssm:*::parameter/aws/service/*"] &&
      !can(s.Resource)
    ])
    error_message = "The plan role must be denied every SSM parameter read except AWS's public /aws/service/ parameters."
  }
}

run "existing_oidc_provider_is_reused" {
  variables {
    enable_github_oidc       = true
    github_repository        = "o/r"
    github_oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  }

  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 0
    error_message = "An existing OIDC provider must be reused, not created again."
  }

  assert {
    condition     = jsondecode(aws_iam_role.github_plan[0].assume_role_policy).Statement[0].Principal.Federated == "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
    error_message = "Trust policy must point at the existing OIDC provider."
  }
}
