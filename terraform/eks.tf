# Release version of the pinned Bottlerocket release (bottlerocket_version) for
# the system node group, in the form managed node groups accept: version plus
# build commit, e.g. "1.71.0-<commit>". Bottlerocket publishes this parameter
# for every release next to the image_id parameter that Karpenter resolves the
# same release through. The plan fails here if the release has no
# aws-k8s-<kubernetes_version> variant.
data "aws_ssm_parameter" "system_node_release_version" {
  name = "/aws/service/bottlerocket/aws-k8s-${var.kubernetes_version}/arm64/${trimprefix(var.bottlerocket_version, "v")}/image_version"
}

locals {
  # Runs only Karpenter and cluster-critical add-ons (CoreDNS and the
  # DaemonSets, which tolerate the taint). The taint keeps application pods
  # off these nodes, so every workload goes through Karpenter, and Karpenter
  # never runs on capacity it manages itself.
  system_node_group = {
    ami_type       = "BOTTLEROCKET_ARM_64"
    instance_types = var.system_node_instance_types
    capacity_type  = "ON_DEMAND"

    # The same Bottlerocket release as the Karpenter nodes. The module default
    # (use_latest_ami_release_version) reads the latest release on every plan,
    # so any apply after a Bottlerocket release would roll these nodes.
    use_latest_ami_release_version = false
    ami_release_version            = nonsensitive(data.aws_ssm_parameter.system_node_release_version.value)

    min_size     = var.system_node_count
    desired_size = var.system_node_count
    max_size     = var.system_node_count + 1

    labels = {
      "karpenter.sh/controller" = "true"
    }

    taints = {
      critical_addons = {
        key    = "CriticalAddonsOnly"
        value  = "true"
        effect = "NO_SCHEDULE"
      }
    }

    # Explicitly encrypted gp3 volumes instead of the AMI defaults, sized like
    # the Karpenter nodes: Bottlerocket OS volume plus a data volume for
    # container images and ephemeral storage.
    block_device_mappings = {
      xvda = {
        device_name = "/dev/xvda"
        ebs = {
          volume_size           = 4
          volume_type           = "gp3"
          encrypted             = true
          delete_on_termination = true
        }
      }
      xvdb = {
        device_name = "/dev/xvdb"
        ebs = {
          volume_size           = 30
          volume_type           = "gp3"
          encrypted             = true
          delete_on_termination = true
        }
      }
    }

    # Provider default_tags do not reach instances launched by the node
    # group's Auto Scaling group; the launch template's tag specifications do.
    launch_template_tags = local.tags
  }

  addon_settings = {
    vpc-cni = {
      before_compute = true
      # Enforces Kubernetes NetworkPolicy (eBPF network policy agent), e.g.
      # the default-deny policy shipped with the developer examples.
      configuration_values = jsonencode({ enableNetworkPolicy = "true" })
    }
    eks-pod-identity-agent = {
      before_compute = true
    }
    kube-proxy = {}
    coredns    = {}
  }

  # most_recent = false: the module installs the version EKS marks as the
  # default for kubernetes_version (data "aws_eks_addon_version"), not the
  # newest build, so an unrelated apply does not upgrade an add-on whenever
  # AWS publishes a build. AWS sets the default per Kubernetes version, so it
  # moves with a Kubernetes upgrade. addon_versions pins exact builds instead.
  cluster_addons = {
    for name, addon in local.addon_settings : name => merge(addon, {
      most_recent   = false
      addon_version = lookup(var.addon_versions, name, null)
    })
  }

  access_policy_arn_prefix = "arn:${data.aws_partition.current.partition}:eks::aws:cluster-access-policy"

  access_entries = merge(
    {
      for arn in var.cluster_admin_principal_arns : arn => {
        principal_arn = arn
        policy_associations = {
          admin = {
            policy_arn   = "${local.access_policy_arn_prefix}/AmazonEKSClusterAdminPolicy"
            access_scope = { type = "cluster" }
          }
        }
      }
    },
    {
      for arn in var.cluster_readonly_principal_arns : arn => {
        principal_arn = arn
        policy_associations = {
          # AdminView (not View) because it includes Secrets, where the Helm
          # provider reads release state when it refreshes during plan. Scoped
          # to kube-system, where every Helm release in this stack lives.
          view = {
            policy_arn = "${local.access_policy_arn_prefix}/AmazonEKSAdminViewPolicy"
            access_scope = {
              type       = "namespace"
              namespaces = ["kube-system"]
            }
          }
        }
      }
    },
  )
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  # Checkov findings on the resources this module creates:
  #checkov:skip=CKV_AWS_39:Public endpoint so the quick start works from a laptop; the private endpoint is on too, and cluster_endpoint_public_access_cidrs restricts the public one.
  #checkov:skip=CKV_AWS_38:0.0.0.0/0 is only the quick-start default of cluster_endpoint_public_access_cidrs; set it to your own CIDRs for anything beyond a POC.
  #checkov:skip=CKV_AWS_37:api, audit and authenticator logs cover access auditing; controllerManager and scheduler logs are high-volume and add cost with little benefit in a POC.
  #checkov:skip=CKV_AWS_58:False positive. The module encrypts Secrets with its own KMS key by default (encryption_config); tests/eks.tftest.hcl asserts the key exists.
  #checkov:skip=CKV_AWS_339:False positive. 1.37 is in EKS standard support; the version list in Checkov 3.4.14 ends at 1.35.
  #checkov:skip=CKV_AWS_338:Control-plane log retention is var.log_retention_days (30 by default) to keep POC costs down; raise it to 365 or more for production.
  #checkov:skip=CKV2_AWS_5:False positive. The cluster security group is attached in the cluster's vpc_config and the node security group through the node group launch template (and by tag to Karpenter nodes); per-node-group and self-managed groups are not created. Checkov follows none of this.

  name               = var.name
  kubernetes_version = var.kubernetes_version

  endpoint_public_access       = true
  endpoint_private_access      = true
  endpoint_public_access_cidrs = var.cluster_endpoint_public_access_cidrs

  enabled_log_types                      = ["api", "audit", "authenticator"]
  cloudwatch_log_group_retention_in_days = var.log_retention_days

  # Kubernetes Secrets are envelope-encrypted with a module-managed KMS key
  # (module default). The cluster admins administer the key too; with no
  # admins listed, the module falls back to the identity running Terraform.
  kms_key_administrators = var.cluster_admin_principal_arns

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = var.enable_cluster_creator_admin_permissions
  access_entries                           = local.access_entries

  # Workload IAM uses EKS Pod Identity, so no IAM OIDC provider is needed.
  enable_irsa = false

  addons = local.cluster_addons

  vpc_id                   = module.vpc.vpc_id
  subnet_ids               = module.vpc.private_subnets
  control_plane_subnet_ids = module.vpc.intra_subnets

  # Only this security group carries the tag, so Karpenter attaches exactly
  # one security group to the nodes it launches.
  node_security_group_tags = {
    "karpenter.sh/discovery" = var.name
  }

  eks_managed_node_groups = {
    system = local.system_node_group
  }
}
