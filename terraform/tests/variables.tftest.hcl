# Input validation: bad values must be rejected at plan time with a clear
# message, before any module internals run.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}

# Skips the EKS module's 30s dataplane wait (time_sleep) on every apply run.
mock_provider "time" {}

run "defaults_are_valid" {
  command = plan

  assert {
    condition     = var.name == "eks-karpenter-poc" && var.kubernetes_version == "1.37" && var.region == "us-east-1"
    error_message = "Unexpected defaults for name, kubernetes_version or region."
  }
}

run "name_too_long_rejected" {
  command = plan

  variables {
    name = "a-very-long-cluster-name" # 24 chars
  }

  expect_failures = [var.name]
}

run "name_uppercase_rejected" {
  command = plan

  variables {
    name = "EKS-poc"
  }

  expect_failures = [var.name]
}

run "vpc_cidr_must_be_slash16" {
  command = plan

  variables {
    vpc_cidr = "10.0.0.0/20"
  }

  expect_failures = [var.vpc_cidr]
}

run "bad_endpoint_cidr_rejected" {
  command = plan

  variables {
    cluster_endpoint_public_access_cidrs = ["not-a-cidr"]
  }

  expect_failures = [var.cluster_endpoint_public_access_cidrs]
}

run "bad_bottlerocket_version_rejected" {
  command = plan

  variables {
    bottlerocket_version = "latest"
  }

  expect_failures = [var.bottlerocket_version]
}

run "unknown_addon_in_addon_versions_rejected" {
  command = plan

  variables {
    addon_versions = {
      aws-ebs-csi-driver = "v1.50.0-eksbuild.1"
    }
  }

  expect_failures = [var.addon_versions]
}

run "bad_addon_version_rejected" {
  command = plan

  variables {
    addon_versions = {
      coredns = "1.13.2"
    }
  }

  expect_failures = [var.addon_versions]
}

run "bad_nodepool_memory_limit_rejected" {
  command = plan

  variables {
    nodepool_memory_limit = "400GB"
  }

  expect_failures = [var.nodepool_memory_limit]
}
