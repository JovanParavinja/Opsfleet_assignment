# TFLint configuration for the root stack and bootstrap/.
#
# Run from terraform/ with an absolute --config, so that --recursive applies
# this file (and the AWS ruleset) to bootstrap/ as well; without it tflint
# looks for a separate config in every module directory:
#
#   tflint --init --config="$PWD/.tflint.hcl"
#   tflint --recursive --config="$PWD/.tflint.hcl"
#
# `make lint` and the CI tflint job run exactly these commands.

config {
  # Also evaluate the registry modules (VPC, EKS, Karpenter) with the values
  # passed to them, so the AWS rules catch e.g. an invalid instance type in a
  # variable. Needs the modules downloaded first (`terraform init`).
  call_module_type = "all"
}

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "aws" {
  enabled = true
  version = "0.50.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}
