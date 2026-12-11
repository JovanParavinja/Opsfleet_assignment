variable "region" {
  description = "AWS region of the state bucket (and the region written to backend.hcl)."
  type        = string
  default     = "us-east-1"
}

variable "name_prefix" {
  description = "Prefix for every resource name. The bucket name adds the account ID and region, so it is kept short enough to stay within S3's 63-character limit."
  type        = string
  default     = "eks-karpenter-poc"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,22}[a-z0-9]$", var.name_prefix))
    error_message = "name_prefix must be 3-24 characters of lowercase letters, digits and hyphens, and must not start or end with a hyphen."
  }
}

variable "state_key" {
  description = "Object key of the root stack's state file inside the bucket."
  type        = string
  default     = "eks-karpenter-poc/terraform.tfstate"
}

variable "enable_github_oidc" {
  description = "Create the GitHub Actions OIDC plan/apply roles (and the OIDC provider unless github_oidc_provider_arn is set). Off by default so the quick start creates only the state bucket."
  type        = bool
  default     = false
}

variable "github_repository" {
  description = "GitHub repository allowed to assume the CI roles, exactly as it appears in the OIDC sub claim: \"owner/name\", or \"owner@OWNER_ID/name@REPO_ID\" for repositories that use GitHub's immutable subject format (the default for repositories created after 2026-07-15). Required when enable_github_oidc is true."
  type        = string
  default     = null

  validation {
    condition     = !var.enable_github_oidc || can(regex("^[A-Za-z0-9_.-]+(@[0-9]+)?/[A-Za-z0-9_.-]+(@[0-9]+)?$", var.github_repository))
    error_message = "github_repository must be set to \"owner/name\" or \"owner@OWNER_ID/name@REPO_ID\" when enable_github_oidc is true."
  }
}

variable "github_oidc_sub_includes_ref" {
  description = "Set to true after setting the repository's OIDC sub claim template to include_claim_keys = [\"repo\", \"context\", \"ref\"] (see docs/ci-cd.md). The apply role then trusts only environment jobs on refs/heads/main, so the branch restriction is enforced by AWS as well as by the GitHub environment, and the plan role's subjects gain the ref (pull requests: refs/pull/*/merge; pushes: refs/heads/main)."
  type        = bool
  default     = false
}

variable "github_oidc_provider_arn" {
  description = "ARN of an existing token.actions.githubusercontent.com OIDC provider to reuse. AWS allows only one per account, so set this if the account already has it; leave null to create it."
  type        = string
  default     = null

  validation {
    condition     = var.github_oidc_provider_arn == null || can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:oidc-provider/token\\.actions\\.githubusercontent\\.com$", var.github_oidc_provider_arn))
    error_message = "github_oidc_provider_arn must be the ARN of a token.actions.githubusercontent.com OIDC provider."
  }
}

variable "github_environment" {
  description = "GitHub environment whose deployment jobs may assume the apply role."
  type        = string
  default     = "production"
}

variable "backend_config_path" {
  description = "Where to write the rendered backend.hcl for the root stack. Defaults to the root stack directory (../backend.hcl)."
  type        = string
  default     = null
}

variable "tags" {
  description = "Extra tags applied to every resource."
  type        = map(string)
  default     = {}
}
