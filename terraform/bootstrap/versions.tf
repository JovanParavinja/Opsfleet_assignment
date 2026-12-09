# Bootstrap stack: creates the remote-state bucket for the root stack and, opt-in,
# the GitHub Actions OIDC identities used by CI/CD.
#
# It deliberately has no `backend` block and keeps local state (terraform.tfstate,
# git-ignored): the bucket it creates cannot store the state of its own creation.
# The local state holds no secrets and can be rebuilt with `terraform import` if lost.

terraform {
  required_version = "~> 1.17"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.9"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = local.tags
  }
}
