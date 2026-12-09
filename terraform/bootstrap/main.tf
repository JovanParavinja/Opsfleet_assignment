data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition

  # Account ID and region make the globally unique bucket name predictable.
  state_bucket_name   = "${var.name_prefix}-tfstate-${local.account_id}-${var.region}"
  backend_config_path = coalesce(var.backend_config_path, "${path.module}/../backend.hcl")

  tags = merge(
    {
      Project    = var.name_prefix
      Stack      = "bootstrap"
      ManagedBy  = "terraform"
      Repository = "github.com/JovanParavinja/Opsfleet_assignment"
    },
    var.tags,
  )
}

################################################################################
# KMS key for state encryption
################################################################################

resource "aws_kms_key" "state" {
  description         = "Encrypts Terraform state in ${local.state_bucket_name}"
  enable_key_rotation = true

  # Equivalent to the AWS default key policy, stated explicitly: the account owns
  # the key and access is granted through IAM policies (see the CI plan role).
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableIAMPolicies"
        Effect    = "Allow"
        Principal = { AWS = "arn:${local.partition}:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
    ]
  })
}

resource "aws_kms_alias" "state" {
  name          = "alias/${var.name_prefix}-tfstate"
  target_key_id = aws_kms_key.state.key_id
}

################################################################################
# State bucket
################################################################################

# force_destroy stays false: the bucket cannot be deleted while it still holds
# state versions, so a stray `terraform destroy` cannot wipe the state history.
resource "aws_s3_bucket" "state" {
  #checkov:skip=CKV_AWS_18:Access logs need a second log bucket with its own lifecycle; the POC bootstrap keeps to one bucket. Use S3 server access logs or CloudTrail S3 data events in production.
  #checkov:skip=CKV_AWS_144:Cross-region replication doubles the buckets and KMS keys for a POC; versioning with 90 days of noncurrent versions covers state rollbacks.
  #checkov:skip=CKV2_AWS_62:Nothing consumes state-bucket events; notifications without a consumer add no security value.
  bucket = local.state_bucket_name
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket = aws_s3_bucket.state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.state.arn
    }
    # One data key per bucket instead of per object: far fewer KMS calls and costs.
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "DenyOutdatedTLS"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
        Condition = { NumericLessThan = { "s3:TlsVersion" = "1.2" } }
      },
    ]
  })

  # S3 rejects concurrent bucket-level configuration calls; apply the policy only
  # after the public access block is in place.
  depends_on = [aws_s3_bucket_public_access_block.state]
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-noncurrent-state"
    status = "Enabled"

    filter {}

    # Keeps 90 days of state history for rollbacks without growing forever.
    noncurrent_version_expiration {
      noncurrent_days = 90
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # Lifecycle rules on noncurrent versions need versioning to be enabled first.
  depends_on = [aws_s3_bucket_versioning.state]
}

################################################################################
# Backend configuration for the root stack
################################################################################

# Consumed by `terraform init -backend-config=backend.hcl` in the root stack.
# kms_key_id is required for the customer managed key to be used: with only
# `encrypt = true` the S3 backend sends an explicit SSE-S3 (AES256) header.
resource "local_file" "backend_config" {
  filename             = local.backend_config_path
  file_permission      = "0644"
  directory_permission = "0755"

  content = <<-EOT
    # Generated by terraform/bootstrap. Do not edit: re-run the bootstrap instead.
    bucket       = "${aws_s3_bucket.state.bucket}"
    key          = "${var.state_key}"
    region       = "${var.region}"
    encrypt      = true
    kms_key_id   = "${aws_kms_key.state.arn}"
    use_lockfile = true
  EOT
}
