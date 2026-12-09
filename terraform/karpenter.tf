locals {
  # Shared by the Pod Identity association and the chart, so they cannot drift.
  karpenter_namespace       = "kube-system"
  karpenter_service_account = "karpenter"

  karpenter_values = {
    replicas = 2

    # Resolve names through the VPC resolver, so the controller never waits
    # for CoreDNS to start.
    dnsPolicy = "Default"

    # Run only on the system node group, never on capacity Karpenter manages.
    nodeSelector = { "karpenter.sh/controller" = "true" }
    tolerations  = [{ key = "CriticalAddonsOnly", operator = "Exists" }]

    serviceAccount = { name = local.karpenter_service_account }

    settings = {
      clusterName       = module.eks.cluster_name
      clusterEndpoint   = module.eks.cluster_endpoint
      interruptionQueue = module.karpenter.queue_name
    }

    # Sizing from the Karpenter getting-started guide. A memory limit equal to
    # the request keeps the controller out of eviction under node pressure; no
    # CPU limit, so it is never throttled.
    controller = {
      resources = {
        requests = { cpu = "1", memory = "1Gi" }
        limits   = { memory = "1Gi" }
      }

      # The system nodes keep the IMDS hop limit at 1, so the controller pod
      # cannot discover its region from instance metadata; set it explicitly.
      env = [{ name = "AWS_REGION", value = var.region }]
    }
  }

  nodepool_chart_dir = "${path.module}/charts/karpenter-nodepools"

  # The Helm provider upgrades a local chart only when its values or its
  # Chart.yaml version change, so a template edit alone would never reach the
  # cluster. A hash of the chart sources, passed as a value, makes every edit
  # an upgrade. Unit tests are left out (they never ship), and line endings
  # are normalised so Windows and Linux checkouts hash the same.
  nodepool_chart_checksum = sha1(join("\n", [
    for f in sort(fileset(local.nodepool_chart_dir, "**")) :
    "${f}:${sha1(replace(file("${local.nodepool_chart_dir}/${f}"), "\r\n", "\n"))}"
    if !startswith(f, "tests/")
  ]))

  # Values for charts/karpenter-nodepools; the contract is in its values.yaml.
  # Instance shapes, disruption and volume sizes keep the chart's defaults.
  nodepool_values = {
    clusterName   = module.eks.cluster_name
    nodeRoleName  = module.karpenter.node_iam_role_name
    amiAlias      = "bottlerocket@${var.bottlerocket_version}"
    tags          = local.tags
    chartChecksum = local.nodepool_chart_checksum

    # Spot first; Karpenter falls back to on-demand when Spot capacity is short.
    capacityTypes = ["spot", "on-demand"]

    # x86 is the default, because amd64-only images crash on arm64. The weight
    # makes Karpenter launch x86 for a pod that fits both pools, but it cannot
    # keep the pod off an existing Graviton node with free room. The taint
    # does: only pods that tolerate arch=arm64 run on Graviton. Graviton is
    # opt-in (arm64 nodeSelector plus the toleration) or preferred (node
    # affinity plus the toleration) for multi-arch images.
    nodePools = {
      x86 = {
        arch        = "amd64"
        weight      = 50
        taints      = []
        cpuLimit    = var.nodepool_cpu_limit
        memoryLimit = var.nodepool_memory_limit
      }
      graviton = {
        arch        = "arm64"
        weight      = 10
        taints      = [{ key = "arch", value = "arm64", effect = "NoSchedule" }]
        cpuLimit    = var.nodepool_cpu_limit
        memoryLimit = var.nodepool_memory_limit
      }
    }
  }
}

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"

  cluster_name = module.eks.cluster_name

  # Controller credentials through EKS Pod Identity (no IRSA).
  namespace                       = local.karpenter_namespace
  service_account                 = local.karpenter_service_account
  create_pod_identity_association = true

  # Confused-deputy guard: Pod Identity can assume the controller role only on
  # behalf of this cluster (aws:SourceArn). The node role's EC2 trust keeps
  # the documented form without conditions: AWS does not document EC2 sending
  # aws:SourceAccount when it assumes an instance role, and a condition EC2
  # does not meet would leave every Karpenter node without credentials.
  iam_role_source_arn_condition = true

  # Fixed name, because the EC2NodeClass references the role by name.
  node_iam_role_use_name_prefix = false
  node_iam_role_name            = "${var.name}-karpenter-node"
  node_iam_role_additional_policies = {
    # Session Manager access to nodes (Bottlerocket control container).
    AmazonSSMManagedInstanceCore = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  # Interruption handling: an SQS queue fed by EventBridge rules. Karpenter
  # drains a node and launches its replacement on a Spot interruption warning,
  # a scheduled maintenance event or an instance stopping or terminating. The
  # module also routes rebalance recommendations, which Karpenter records as
  # events but does not act on.
  enable_spot_termination   = true
  queue_managed_sse_enabled = true
}

# CRDs ship in their own chart because Helm installs, but never upgrades, a
# chart's crds/ directory.
resource "helm_release" "karpenter_crd" {
  name       = "karpenter-crd"
  namespace  = local.karpenter_namespace
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter-crd"
  version    = var.karpenter_version

  depends_on = [module.eks]
}

resource "helm_release" "karpenter" {
  name       = "karpenter"
  namespace  = local.karpenter_namespace
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter"
  version    = var.karpenter_version
  skip_crds  = true

  values = [yamlencode(local.karpenter_values)]

  # The whole EKS module (not just the outputs referenced above): the
  # controller needs the system node group to run on, and on destroy it must
  # outlive its node pools while the node group is still there.
  depends_on = [helm_release.karpenter_crd, module.karpenter, module.eks]
}

# EC2NodeClass and NodePools. Destroyed before the controller, so Karpenter is
# still running to terminate the instances it launched.
resource "helm_release" "karpenter_nodepools" {
  name      = "karpenter-nodepools"
  namespace = local.karpenter_namespace
  chart     = local.nodepool_chart_dir

  values = [yamlencode(local.nodepool_values)]

  depends_on = [helm_release.karpenter]
}
