output "state_bucket_name" {
  description = "S3 bucket holding the root stack's state (CI variable TF_STATE_BUCKET)."
  value       = aws_s3_bucket.state.bucket
}

output "state_kms_key_arn" {
  description = "KMS key encrypting the state; pass it as the backend's kms_key_id."
  value       = aws_kms_key.state.arn
}

output "backend_config_path" {
  description = "Path of the rendered backend.hcl for `terraform init -backend-config`."
  value       = local_file.backend_config.filename
}

output "github_plan_role_arn" {
  description = "Role for terraform plan on pull requests and pushes to main (CI variable AWS_PLAN_ROLE_ARN); null unless enable_github_oidc."
  value       = one(aws_iam_role.github_plan[*].arn)
}

output "github_apply_role_arn" {
  description = "Role for terraform apply from the GitHub environment (CI variable AWS_APPLY_ROLE_ARN); null unless enable_github_oidc."
  value       = one(aws_iam_role.github_apply[*].arn)
}
