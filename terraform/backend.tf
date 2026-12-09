# Partial S3 backend configuration. The bucket, key and region come from the
# backend.hcl file that the bootstrap stack renders (git-ignored):
#
#   terraform init -backend-config=backend.hcl
#
# Locking uses the S3 native lockfile (use_lockfile = true), so no DynamoDB
# table is needed.
terraform {
  backend "s3" {}
}
