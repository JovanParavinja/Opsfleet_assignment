variable "region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Name of the cluster; also used as the prefix for VPC, IAM and Karpenter resources. At most 20 characters, because the EKS module derives IAM name_prefix values from it (AWS limit: 38 characters)."
  type        = string
  default     = "eks-karpenter-poc"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,19}$", var.name))
    error_message = "name must be 3-20 characters of lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version (major.minor). Upgrade one minor version at a time, after bumping karpenter_version to a release that supports it and bottlerocket_version to a release with its aws-k8s-<version> variant (docs/operations.md)."
  type        = string
  default     = "1.37"

  validation {
    condition     = can(regex("^1\\.[0-9]+$", var.kubernetes_version))
    error_message = "kubernetes_version must be in major.minor form, e.g. \"1.37\"."
  }
}

variable "vpc_cidr" {
  description = "IPv4 CIDR of the new VPC. Must be a /16: the subnet layout carves /19 private and /24 public and intra subnets out of it."
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && try(split("/", var.vpc_cidr)[1] == "16" && cidrhost(var.vpc_cidr, 0) == split("/", var.vpc_cidr)[0], false)
    error_message = "vpc_cidr must be an IPv4 network address with a /16 prefix, e.g. \"10.0.0.0/16\"."
  }
}

variable "az_count" {
  description = "Number of availability zones to spread subnets and nodes across."
  type        = number
  default     = 3

  validation {
    condition     = contains([2, 3], var.az_count)
    error_message = "az_count must be 2 or 3."
  }
}

variable "excluded_az_ids" {
  description = "AZ IDs (not names, which differ per account) to skip, e.g. AZs where EKS cannot place control-plane ENIs. The default excludes use1-az3 in us-east-1."
  type        = list(string)
  default     = ["use1-az3"]
}

variable "one_nat_gateway_per_az" {
  description = "Create one NAT gateway per AZ (highly available) instead of a single shared one (cheaper, the POC default)."
  type        = bool
  default     = false
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "IPv4 CIDRs allowed to reach the public EKS API endpoint. Defaults to anywhere so the quick start works without edits; restrict it for anything long-lived."
  type        = list(string)
  default     = ["0.0.0.0/0"]

  validation {
    condition     = length(var.cluster_endpoint_public_access_cidrs) > 0 && alltrue([for cidr in var.cluster_endpoint_public_access_cidrs : can(cidrnetmask(cidr))])
    error_message = "cluster_endpoint_public_access_cidrs must be a non-empty list of IPv4 CIDRs."
  }
}

variable "enable_cluster_creator_admin_permissions" {
  description = "Grant the identity running Terraform cluster-admin via an access entry. Convenient for a single human applier; turn it off when CI applies and list admins explicitly instead."
  type        = bool
  default     = true
}

variable "cluster_admin_principal_arns" {
  description = "IAM role or user ARNs granted AmazonEKSClusterAdminPolicy; they also become key administrators of the cluster's KMS key (when empty, the identity running Terraform does). Do not include the Terraform caller while enable_cluster_creator_admin_permissions is true (duplicate access entry)."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for arn in var.cluster_admin_principal_arns : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:(role|user)/.+$", arn))])
    error_message = "cluster_admin_principal_arns must contain IAM role or user ARNs (not STS assumed-role session ARNs)."
  }
}

variable "cluster_readonly_principal_arns" {
  description = "IAM role or user ARNs granted AmazonEKSAdminViewPolicy in the kube-system namespace, where every Helm release lives (read-only, including Secrets, which the Helm provider needs to refresh releases during plan)."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for arn in var.cluster_readonly_principal_arns : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:(role|user)/.+$", arn))])
    error_message = "cluster_readonly_principal_arns must contain IAM role or user ARNs (not STS assumed-role session ARNs)."
  }

  validation {
    condition     = length(setintersection(var.cluster_readonly_principal_arns, var.cluster_admin_principal_arns)) == 0
    error_message = "A principal cannot be both a cluster admin and read-only; remove it from one of the lists."
  }
}

variable "system_node_instance_types" {
  description = "Graviton instance types for the managed node group that runs Karpenter and CoreDNS."
  type        = list(string)
  default     = ["m7g.large"]

  validation {
    condition     = length(var.system_node_instance_types) > 0
    error_message = "system_node_instance_types must contain at least one instance type."
  }
}

variable "system_node_count" {
  description = "Number of system nodes. At least 2, so the two Karpenter replicas run on different nodes."
  type        = number
  default     = 2

  validation {
    condition     = var.system_node_count >= 2 && floor(var.system_node_count) == var.system_node_count
    error_message = "system_node_count must be a whole number of at least 2."
  }
}

variable "karpenter_version" {
  description = "Karpenter Helm chart version (used for both karpenter-crd and karpenter)."
  type        = string
  default     = "1.15.4"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.karpenter_version))
    error_message = "karpenter_version must be a semantic version without a leading v, e.g. \"1.15.4\"."
  }
}

variable "bottlerocket_version" {
  description = "Bottlerocket release for every node: the EC2NodeClass AMI alias (Karpenter nodes) and the system node group's AMI release version. Bumping it makes Karpenter replace its nodes gradually (drift), within the disruption budget, and rolls the system node group once. It must ship the aws-k8s-<kubernetes_version> variant, otherwise the plan fails (the system node group's SSM lookup): bump it before kubernetes_version (docs/operations.md)."
  type        = string
  default     = "v1.71.0"

  validation {
    condition     = can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+$", var.bottlerocket_version))
    error_message = "bottlerocket_version must be a pinned release such as \"v1.71.0\" (not \"latest\")."
  }
}

variable "addon_versions" {
  description = "Exact EKS add-on builds, keyed by add-on name (vpc-cni, eks-pod-identity-agent, kube-proxy, coredns), e.g. { coredns = \"v1.13.2-eksbuild.1\" }. Add-ons not listed get the version EKS marks as the default for kubernetes_version. A listed build must support kubernetes_version, so update it in the same change as a Kubernetes upgrade."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for name in keys(var.addon_versions) : contains(["vpc-cni", "eks-pod-identity-agent", "kube-proxy", "coredns"], name)])
    error_message = "addon_versions keys must be add-ons this stack installs: vpc-cni, eks-pod-identity-agent, kube-proxy or coredns."
  }

  validation {
    condition     = alltrue([for version in values(var.addon_versions) : can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+-eksbuild\\.[0-9]+$", version))])
    error_message = "addon_versions values must be EKS add-on builds such as \"v1.13.2-eksbuild.1\"."
  }
}

variable "nodepool_cpu_limit" {
  description = "Maximum total vCPUs each Karpenter node pool may provision (cost guardrail)."
  type        = number
  default     = 100

  validation {
    condition     = var.nodepool_cpu_limit > 0
    error_message = "nodepool_cpu_limit must be greater than 0."
  }
}

variable "nodepool_memory_limit" {
  description = "Maximum total memory each Karpenter node pool may provision (cost guardrail), as a Kubernetes quantity in Gi or Ti, e.g. \"400Gi\"."
  type        = string
  default     = "400Gi"

  validation {
    condition     = can(regex("^[1-9][0-9]*(Gi|Ti)$", var.nodepool_memory_limit))
    error_message = "nodepool_memory_limit must be a whole number of Gi or Ti, e.g. \"400Gi\" or \"1Ti\"."
  }
}

variable "log_retention_days" {
  description = "Retention in days for the EKS control-plane and VPC flow log groups."
  type        = number
  default     = 30

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value CloudWatch Logs accepts (1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288 or 3653)."
  }
}

variable "tags" {
  description = "Extra tags applied to every AWS resource (via provider default_tags) and to Karpenter-launched instances."
  type        = map(string)
  default     = {}
}
