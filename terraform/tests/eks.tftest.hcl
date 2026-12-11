# EKS cluster: version, system node group placement rules, add-ons and access
# entries. Assertions read what the EKS module actually received (its outputs
# under mock apply), not the locals that feed it, so an unwired local fails a
# test. Locals are asserted only where the module exposes nothing to read.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}

# Skips the EKS module's 30s dataplane wait (time_sleep) on every apply run.
mock_provider "time" {}

run "cluster_version_and_endpoint" {
  command = apply

  assert {
    condition     = module.eks.cluster_version == "1.37"
    error_message = "The cluster must run EKS 1.37."
  }

  assert {
    condition     = output.configure_kubectl == "aws eks update-kubeconfig --region us-east-1 --name eks-karpenter-poc"
    error_message = "configure_kubectl must print the update-kubeconfig command for this cluster."
  }

  assert {
    condition     = module.eks.kms_key_arn != null
    error_message = "Kubernetes Secrets must be envelope-encrypted with the module's KMS key."
  }
}

run "system_node_group_is_tainted_graviton_on_demand" {
  command = apply

  assert {
    condition     = module.eks.eks_managed_node_groups["system"].node_group_labels["karpenter.sh/controller"] == "true"
    error_message = "System nodes need the label the Karpenter controller selects."
  }

  assert {
    condition = length(module.eks.eks_managed_node_groups["system"].node_group_taints) == 1 && alltrue([
      for t in module.eks.eks_managed_node_groups["system"].node_group_taints :
      t.key == "CriticalAddonsOnly" && t.value == "true" && t.effect == "NO_SCHEDULE"
    ])
    error_message = "System nodes must carry exactly the CriticalAddonsOnly=true:NoSchedule taint."
  }

  # The node group submodule exposes no AMI or capacity type output. The
  # label and taint assertions above prove that local.system_node_group is
  # the map the module receives.
  assert {
    condition     = local.system_node_group.ami_type == "BOTTLEROCKET_ARM_64" && local.system_node_group.capacity_type == "ON_DEMAND"
    error_message = "System nodes must be on-demand Graviton (Bottlerocket arm64)."
  }
}

# Block device mappings go into the node group's launch template, which the
# module does not expose; see the wiring proof in the run above.
run "system_node_volumes_encrypted" {
  command = plan

  assert {
    condition     = toset([for m in values(local.system_node_group.block_device_mappings) : m.device_name]) == toset(["/dev/xvda", "/dev/xvdb"])
    error_message = "System nodes must map both Bottlerocket volumes: OS (/dev/xvda) and data (/dev/xvdb)."
  }

  assert {
    condition = alltrue([
      for m in values(local.system_node_group.block_device_mappings) :
      m.ebs.encrypted && m.ebs.volume_type == "gp3" && m.ebs.delete_on_termination
    ])
    error_message = "System node volumes must be encrypted gp3 volumes deleted with the instance."
  }
}

# The system nodes run the Bottlerocket release pinned in bottlerocket_version,
# the same one as the Karpenter nodes, instead of whatever is latest when a
# plan runs. Like the AMI type, the release version is not exposed by the node
# group submodule; the wiring proof is in system_node_group_is_tainted_graviton_on_demand.
run "system_node_ami_pinned_to_bottlerocket_version" {
  command = plan

  override_data {
    target = data.aws_ssm_parameter.system_node_release_version
    values = {
      value = "1.71.0-6d4f3a1c"
    }
  }

  assert {
    condition     = data.aws_ssm_parameter.system_node_release_version.name == "/aws/service/bottlerocket/aws-k8s-1.37/arm64/1.71.0/image_version"
    error_message = "The release version must come from the public SSM parameter of the pinned Bottlerocket release (arm64, aws-k8s-1.37 variant)."
  }

  assert {
    condition     = local.system_node_group.use_latest_ami_release_version == false
    error_message = "The system node group must not follow the latest AMI release on every plan."
  }

  assert {
    condition     = local.system_node_group.ami_release_version == "1.71.0-6d4f3a1c"
    error_message = "The system node group must run the release version the SSM parameter returns."
  }
}

run "system_node_ami_follows_version_variables" {
  command = plan

  variables {
    kubernetes_version   = "1.38"
    bottlerocket_version = "v1.72.3"
  }

  assert {
    condition     = data.aws_ssm_parameter.system_node_release_version.name == "/aws/service/bottlerocket/aws-k8s-1.38/arm64/1.72.3/image_version"
    error_message = "The SSM parameter must follow kubernetes_version and bottlerocket_version (without its leading v)."
  }
}

# Add-ons get the version EKS marks as the default for the cluster's
# Kubernetes version, not the newest build, so an unrelated apply never
# upgrades them. most_recent is only visible in the local (see above).
run "addons_use_default_version" {
  command = apply

  assert {
    condition     = alltrue([for addon in values(local.cluster_addons) : addon.most_recent == false])
    error_message = "Every add-on must set most_recent = false, or any apply upgrades it to the newest build."
  }

  assert {
    condition     = alltrue([for addon in values(module.eks.cluster_addons) : addon.addon_version == "v1.0.0-eksbuild.1"])
    error_message = "Without addon_versions, every add-on must get the version the module resolves for the cluster's Kubernetes version."
  }
}

run "addon_versions_pin_exact_builds" {
  command = apply

  variables {
    addon_versions = {
      coredns = "v1.13.2-eksbuild.1"
    }
  }

  assert {
    condition     = module.eks.cluster_addons["coredns"].addon_version == "v1.13.2-eksbuild.1"
    error_message = "An add-on listed in addon_versions must be installed at exactly that version."
  }

  assert {
    condition     = module.eks.cluster_addons["kube-proxy"].addon_version == "v1.0.0-eksbuild.1"
    error_message = "Add-ons not listed in addon_versions must keep the resolved default version."
  }
}

run "vpc_cni_enforces_network_policy" {
  command = apply

  assert {
    condition     = jsondecode(module.eks.cluster_addons["vpc-cni"].configuration_values).enableNetworkPolicy == "true"
    error_message = "vpc-cni must enable network policy, or NetworkPolicy objects are silently ignored."
  }

  assert {
    condition     = toset(keys(module.eks.cluster_addons)) == toset(["vpc-cni", "eks-pod-identity-agent", "kube-proxy", "coredns"])
    error_message = "The cluster must run exactly the vpc-cni, eks-pod-identity-agent, kube-proxy and coredns add-ons."
  }

  # cluster_addons merges the before- and after-compute add-ons, so the
  # ordering flag is only visible in the local.
  assert {
    condition     = local.cluster_addons["vpc-cni"].before_compute && local.cluster_addons["eks-pod-identity-agent"].before_compute
    error_message = "vpc-cni and the Pod Identity agent must exist before any node joins."
  }
}

run "explicit_admins_and_readonly_entries" {
  command = apply

  variables {
    enable_cluster_creator_admin_permissions = false
    cluster_admin_principal_arns             = ["arn:aws:iam::123456789012:role/apply"]
    cluster_readonly_principal_arns          = ["arn:aws:iam::123456789012:role/plan"]
  }

  assert {
    condition     = toset(keys(module.eks.access_entries)) == toset(["arn:aws:iam::123456789012:role/apply", "arn:aws:iam::123456789012:role/plan"])
    error_message = "Only the listed principals may get access entries when creator permissions are off."
  }

  assert {
    condition = (
      endswith(module.eks.access_policy_associations["arn:aws:iam::123456789012:role/apply_admin"].policy_arn, "/AmazonEKSClusterAdminPolicy") &&
      module.eks.access_policy_associations["arn:aws:iam::123456789012:role/apply_admin"].access_scope[0].type == "cluster"
    )
    error_message = "Admin principals must get AmazonEKSClusterAdminPolicy, cluster-wide."
  }

  # Every Helm release (and its release Secrets) lives in kube-system, so the
  # plan role needs nothing outside it.
  assert {
    condition = (
      endswith(module.eks.access_policy_associations["arn:aws:iam::123456789012:role/plan_view"].policy_arn, "/AmazonEKSAdminViewPolicy") &&
      module.eks.access_policy_associations["arn:aws:iam::123456789012:role/plan_view"].access_scope[0].type == "namespace" &&
      toset(module.eks.access_policy_associations["arn:aws:iam::123456789012:role/plan_view"].access_scope[0].namespaces) == toset(["kube-system"])
    )
    error_message = "Read-only principals must get AmazonEKSAdminViewPolicy scoped to the kube-system namespace."
  }
}

run "no_extra_access_entries_by_default" {
  command = apply

  assert {
    condition     = keys(module.eks.access_entries) == ["cluster_creator"]
    error_message = "The quick start relies on cluster creator permissions only."
  }
}
