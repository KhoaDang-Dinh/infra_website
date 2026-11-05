# Inputs that must already exist (envs/bootstrap/artifacts): a plan fails early,
# with a clear lookup error, when the artifact bucket or the backend ECR
# repository is missing.

data "aws_ecr_repository" "backend" {
  name = var.ecr_repository_name
}

data "aws_s3_bucket" "artifacts" {
  bucket = var.artifact_bucket_name
}
