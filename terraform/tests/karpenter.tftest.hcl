# Karpenter wiring: interruption handling, controller placement, chart pins,
# node-pool values and the Pod Identity binding. Assertions decode the values
# the Helm releases actually receive (under mock apply), not the locals that
# build them, so a value that never reaches a release fails a test.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}

# Skips the EKS module's 30s dataplane wait (time_sleep) on every apply run.
mock_provider "time" {}

run "interruption_queue_wired_into_controller" {
  command = apply

  assert {
    condition     = yamldecode(helm_release.karpenter.values[0]).settings.interruptionQueue == module.karpenter.queue_name
    error_message = "The controller must consume the interruption queue the module creates."
  }

  assert {
    condition     = yamldecode(helm_release.karpenter.values[0]).settings.clusterName == module.eks.cluster_name
    error_message = "The controller must manage this cluster."
  }

  assert {
    condition     = output.karpenter_interruption_queue_name == module.karpenter.queue_name
    error_message = "karpenter_interruption_queue_name must expose the module's queue."
  }
}

run "controller_pinned_to_system_nodes" {
  command = apply

  assert {
    condition     = yamldecode(helm_release.karpenter.values[0]).nodeSelector["karpenter.sh/controller"] == "true" && yamldecode(helm_release.karpenter.values[0]).replicas == 2
    error_message = "Two controller replicas must run on the system node group."
  }

  assert {
    condition     = contains([for t in yamldecode(helm_release.karpenter.values[0]).tolerations : t.key], "CriticalAddonsOnly")
    error_message = "The controller must tolerate the system node group's taint."
  }
}

run "controller_region_comes_from_env" {
  command = apply

  variables {
    region = "eu-west-1"
  }

  assert {
    condition     = [for e in yamldecode(helm_release.karpenter.values[0]).controller.env : e.value if e.name == "AWS_REGION"] == ["eu-west-1"]
    error_message = "The controller needs AWS_REGION = var.region: IMDS hop limit 1 on the system nodes keeps it from discovering the region."
  }
}

run "charts_pinned_to_1_15_4" {
  command = apply

  assert {
    condition     = helm_release.karpenter.version == "1.15.4" && helm_release.karpenter_crd.version == "1.15.4"
    error_message = "Both Karpenter charts must be pinned to 1.15.4."
  }

  assert {
    condition     = helm_release.karpenter.skip_crds == true
    error_message = "CRDs must come from the karpenter-crd release, which Helm upgrades."
  }
}

run "nodepool_values_cover_both_arches_and_capacity_types" {
  command = apply

  assert {
    condition     = yamldecode(helm_release.karpenter_nodepools.values[0]).nodePools.x86.arch == "amd64" && yamldecode(helm_release.karpenter_nodepools.values[0]).nodePools.graviton.arch == "arm64"
    error_message = "One node pool per architecture: x86 (amd64) and graviton (arm64)."
  }

  assert {
    condition     = yamldecode(helm_release.karpenter_nodepools.values[0]).capacityTypes == ["spot", "on-demand"]
    error_message = "Node pools must allow Spot with on-demand fallback."
  }

  assert {
    condition     = yamldecode(helm_release.karpenter_nodepools.values[0]).amiAlias == "bottlerocket@v1.71.0"
    error_message = "The Bottlerocket AMI alias must be pinned."
  }

  assert {
    condition     = yamldecode(helm_release.karpenter_nodepools.values[0]).nodeRoleName == "eks-karpenter-poc-karpenter-node" && module.karpenter.node_iam_role_name == "eks-karpenter-poc-karpenter-node"
    error_message = "The EC2NodeClass must reference the module's node role by its fixed name."
  }
}

# The weight only picks the pool for new nodes; the scheduler can still place a
# pod without an arch selector on an existing Graviton node. The taint is what
# keeps pods that do not tolerate it (amd64-only images) on x86.
run "graviton_pool_tainted_x86_stays_default" {
  command = apply

  assert {
    condition     = yamldecode(helm_release.karpenter_nodepools.values[0]).nodePools.graviton.taints == [{ key = "arch", value = "arm64", effect = "NoSchedule" }]
    error_message = "The graviton pool must carry the arch=arm64:NoSchedule taint, so only pods that tolerate it run on Graviton."
  }

  assert {
    condition     = length(try(yamldecode(helm_release.karpenter_nodepools.values[0]).nodePools.x86.taints, [])) == 0
    error_message = "The x86 pool must stay untainted: it is where pods without tolerations run."
  }

  assert {
    condition     = yamldecode(helm_release.karpenter_nodepools.values[0]).nodePools.x86.weight > yamldecode(helm_release.karpenter_nodepools.values[0]).nodePools.graviton.weight
    error_message = "x86 must outweigh graviton, so pods that fit both pools get new x86 capacity."
  }
}

run "nodepool_limits_default" {
  command = apply

  assert {
    condition = alltrue([
      for pool in values(yamldecode(helm_release.karpenter_nodepools.values[0]).nodePools) :
      pool.cpuLimit == 100 && pool.memoryLimit == "400Gi"
    ])
    error_message = "Each node pool must default to 100 vCPUs and 400Gi of memory."
  }
}

run "nodepool_limits_follow_variables" {
  command = apply

  variables {
    nodepool_cpu_limit    = 32
    nodepool_memory_limit = "1Ti"
  }

  assert {
    condition = alltrue([
      for pool in values(yamldecode(helm_release.karpenter_nodepools.values[0]).nodePools) :
      pool.cpuLimit == 32 && pool.memoryLimit == "1Ti"
    ])
    error_message = "nodepool_cpu_limit and nodepool_memory_limit must reach both node pools."
  }
}

run "nodepool_chart_checksum_set" {
  command = apply

  assert {
    condition     = can(regex("^[0-9a-f]{40}$", yamldecode(helm_release.karpenter_nodepools.values[0]).chartChecksum))
    error_message = "The node-pool release must carry a SHA-1 of the chart sources, so template edits trigger a Helm upgrade."
  }
}

run "pod_identity_not_irsa" {
  command = apply

  assert {
    condition     = module.karpenter.namespace == "kube-system" && module.karpenter.service_account == "karpenter"
    error_message = "The Pod Identity association must target kube-system/karpenter."
  }

  assert {
    condition     = yamldecode(helm_release.karpenter.values[0]).serviceAccount.name == module.karpenter.service_account
    error_message = "The chart's ServiceAccount must match the Pod Identity association."
  }

  assert {
    condition     = module.eks.oidc_provider_arn == null
    error_message = "No IAM OIDC provider: workload IAM uses EKS Pod Identity, not IRSA."
  }
}
