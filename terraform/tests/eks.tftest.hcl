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
