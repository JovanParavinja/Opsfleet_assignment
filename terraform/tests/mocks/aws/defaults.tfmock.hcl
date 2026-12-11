# Realistic values for computed attributes that module internals parse or the
# AWS provider validates (ARNs, IDs, JSON policies, base64, AZ lists). Without
# them the mock provider returns random strings, which break jsondecode,
# base64decode, ARN validation and similar.

################################################################################
# Data sources
################################################################################

mock_data "aws_partition" {
  defaults = {
    partition  = "aws"
    dns_suffix = "amazonaws.com"
  }
}

mock_data "aws_caller_identity" {
  defaults = {
    account_id = "123456789012"
    arn        = "arn:aws:iam::123456789012:user/mock"
    user_id    = "AIDAMOCKUSERID000000"
  }
}

mock_data "aws_iam_session_context" {
  defaults = {
    arn        = "arn:aws:iam::123456789012:user/mock"
    issuer_arn = "arn:aws:iam::123456789012:user/mock"
  }
}

mock_data "aws_region" {
  defaults = {
    region = "us-east-1"
    name   = "us-east-1"
  }
}

mock_data "aws_iam_policy_document" {
  defaults = {
    json          = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    minified_json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
  }
}

# Four AZs, one of which (use1-az3) is excluded by default.
mock_data "aws_availability_zones" {
  defaults = {
    names    = ["us-east-1a", "us-east-1b", "us-east-1c", "us-east-1d"]
    zone_ids = ["use1-az1", "use1-az2", "use1-az3", "use1-az4"]
  }
}

# aws_eks_addon validates addon_version as a semantic version.
mock_data "aws_eks_addon_version" {
  defaults = {
    version = "v1.0.0-eksbuild.1"
  }
}

# The system node group's Bottlerocket release version, in the form the public
# .../<version>/image_version parameter holds: version plus build commit.
mock_data "aws_ssm_parameter" {
  defaults = {
    value = "1.71.0-00000000"
  }
}

################################################################################
# Resources
################################################################################

mock_resource "aws_iam_role" {
  defaults = {
    arn = "arn:aws:iam::123456789012:role/mock"
  }
}

mock_resource "aws_iam_policy" {
  defaults = {
    arn = "arn:aws:iam::123456789012:policy/mock"
  }
}

mock_resource "aws_cloudwatch_log_group" {
  defaults = {
    arn = "arn:aws:logs:us-east-1:123456789012:log-group:mock"
  }
}

mock_resource "aws_eks_cluster" {
  defaults = {
    arn                   = "arn:aws:eks:us-east-1:123456789012:cluster/mock"
    endpoint              = "https://MOCK.gr7.us-east-1.eks.amazonaws.com"
    certificate_authority = [{ data = "bW9jaw==" }] # base64("mock")
  }
}

mock_resource "aws_launch_template" {
  defaults = {
    id              = "lt-0123456789abcdef0"
    arn             = "arn:aws:ec2:us-east-1:123456789012:launch-template/lt-0123456789abcdef0"
    default_version = 1
    latest_version  = 1
  }
}

mock_resource "aws_sqs_queue" {
  defaults = {
    arn = "arn:aws:sqs:us-east-1:123456789012:mock"
    url = "https://sqs.us-east-1.amazonaws.com/123456789012/mock"
  }
}
