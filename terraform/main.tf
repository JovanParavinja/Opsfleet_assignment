data "aws_partition" "current" {}

data "aws_availability_zones" "available" {
  #checkov:skip=CKV_AWS_394:Pinning zone IDs would tie the stack to one region. A new AZ cannot widen the VPC: local.azs keeps only the first az_count eligible zones, minus excluded_az_ids.
  state = "available"

  # Regular AZs only: Local Zones and Wavelength Zones are opt-in.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  tags = merge(
    {
      Project    = var.name
      ManagedBy  = "terraform"
      Repository = "github.com/JovanParavinja/Opsfleet_assignment"
    },
    var.tags,
  )

  # AZs are filtered by ID because names map to different physical zones in
  # every account. names and zone_ids come back index-aligned.
  eligible_azs = [
    for i, az in data.aws_availability_zones.available.names : az
    if !contains(var.excluded_az_ids, data.aws_availability_zones.available.zone_ids[i])
  ]
  azs = slice(local.eligible_azs, 0, min(var.az_count, length(local.eligible_azs)))
}

# Stops the plan with an actionable message when the region has too few usable
# AZs, instead of letting the VPC module silently reuse zones.
resource "terraform_data" "az_guard" {
  lifecycle {
    precondition {
      condition     = length(local.eligible_azs) >= var.az_count
      error_message = "Region ${var.region} has ${length(local.eligible_azs)} eligible AZ(s) after excluding AZ IDs ${jsonencode(var.excluded_az_ids)}, but az_count is ${var.az_count}. Lower az_count or change excluded_az_ids."
    }
  }
}
