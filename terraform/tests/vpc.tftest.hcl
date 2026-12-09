# Network layout: subnet CIDR math, AZ selection by ID, discovery tags and the
# NAT gateway trade-off.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}

# Skips the EKS module's 30s dataplane wait (time_sleep) on every apply run.
mock_provider "time" {}

run "subnets_have_expected_cidrs" {
  command = plan

  assert {
    condition     = local.private_subnets == ["10.0.0.0/19", "10.0.32.0/19", "10.0.64.0/19"]
    error_message = "Private subnets must be /19s at the start of the VPC range."
  }

  assert {
    condition     = local.public_subnets == ["10.0.96.0/24", "10.0.97.0/24", "10.0.98.0/24"]
    error_message = "Public subnets must be /24s starting at 10.0.96.0."
  }

  assert {
    condition     = local.intra_subnets == ["10.0.100.0/24", "10.0.101.0/24", "10.0.102.0/24"]
    error_message = "Intra subnets must be /24s starting at 10.0.100.0."
  }
}

run "excluded_az_ids_are_skipped" {
  command = plan

  assert {
    condition     = local.azs == ["us-east-1a", "us-east-1b", "us-east-1d"]
    error_message = "use1-az3 (us-east-1c in the mock) must be excluded."
  }
}

run "too_few_azs_fails_clearly" {
  command = plan

  override_data {
    target = data.aws_availability_zones.available
    values = {
      names    = ["us-east-1a", "us-east-1c"]
      zone_ids = ["use1-az1", "use1-az3"]
    }
  }

  expect_failures = [terraform_data.az_guard]
}

run "private_subnets_tagged_for_karpenter_discovery" {
  command = plan

  assert {
    condition     = local.private_subnet_tags["karpenter.sh/discovery"] == "eks-karpenter-poc" && local.private_subnet_tags["kubernetes.io/role/internal-elb"] == "1"
    error_message = "Private subnets need the Karpenter discovery and internal-elb tags."
  }
}

run "single_nat_by_default" {
  command = apply

  assert {
    condition     = length(module.vpc.natgw_ids) == 1
    error_message = "A single NAT gateway is the POC default."
  }
}

run "nat_per_az_when_enabled" {
  command = apply

  variables {
    one_nat_gateway_per_az = true
  }

  assert {
    condition     = length(module.vpc.natgw_ids) == 3
    error_message = "one_nat_gateway_per_az must create one NAT gateway per AZ."
  }
}
