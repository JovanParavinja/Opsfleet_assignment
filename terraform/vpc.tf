locals {
  # Large private subnets for nodes and pod IPs (the VPC CNI gives every pod a
  # VPC address), small public subnets for NAT and future load balancers, and
  # intra subnets (no internet route) for the EKS control-plane ENIs.
  private_subnets = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 3, i)]
  public_subnets  = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 8, 96 + i)]
  intra_subnets   = [for i in range(var.az_count) : cidrsubnet(var.vpc_cidr, 8, 100 + i)]

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
    # Karpenter discovers the subnets it launches nodes into by this tag.
    "karpenter.sh/discovery" = var.name
  }
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  # Checkov findings on the resources this module creates:
  #checkov:skip=CKV_AWS_338:Flow log retention is var.log_retention_days (30 by default) to keep POC costs down; raise it to 365 or more for production.
  #checkov:skip=CKV2_AWS_12:False positive. The module adopts the default security group and removes all its rules (manage_default_security_group defaults to true with no rules); Checkov cannot follow the dynamic rule blocks.

  name = var.name
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets = local.private_subnets
  public_subnets  = local.public_subnets
  intra_subnets   = local.intra_subnets

  # A single NAT gateway is the one deliberate POC trade-off against multi-AZ
  # resilience; one_nat_gateway_per_az removes that single point of failure.
  enable_nat_gateway     = true
  single_nat_gateway     = !var.one_nat_gateway_per_az
  one_nat_gateway_per_az = var.one_nat_gateway_per_az

  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }
  private_subnet_tags = local.private_subnet_tags

  enable_flow_log                                 = true
  create_flow_log_cloudwatch_iam_role             = true
  create_flow_log_cloudwatch_log_group            = true
  flow_log_cloudwatch_log_group_retention_in_days = var.log_retention_days
}

# Free gateway endpoint: S3 traffic from the nodes (ECR image layers among it)
# bypasses the NAT gateway.
module "vpc_endpoints" {
  source  = "terraform-aws-modules/vpc/aws//modules/vpc-endpoints"
  version = "6.9.0"

  #checkov:skip=CKV2_AWS_5:False positive. The module creates no security group here (create_security_group defaults to false, and a gateway endpoint takes none).

  vpc_id = module.vpc.vpc_id

  endpoints = {
    s3 = {
      service         = "s3"
      service_type    = "Gateway"
      route_table_ids = module.vpc.private_route_table_ids
      tags            = { Name = "${var.name}-s3" }
    }
  }
}
