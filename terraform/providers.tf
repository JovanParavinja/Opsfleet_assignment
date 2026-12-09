provider "aws" {
  region = var.region

  default_tags {
    tags = local.tags
  }
}

# Configured from the cluster created in the same apply (the upstream
# terraform-aws-modules/eks Karpenter pattern). Exec auth fetches a fresh token
# on every call, so long applies never run into an expired token. Requires the
# AWS CLI wherever Terraform runs.
provider "helm" {
  kubernetes = {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
    }
  }
}
