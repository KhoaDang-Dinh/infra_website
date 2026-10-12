output "artifact_bucket_name" {
  description = "Private S3 bucket containing immutable application releases."
  value       = aws_s3_bucket.artifacts.bucket
}

output "terraform_state_bucket_name" {
  description = "Versioned S3 bucket used by the global/dev/prod Terraform backends."
  value       = aws_s3_bucket.terraform_state.bucket
}

output "ecr_repository_name" {
  description = "ECR repository name for Axoview backend images."
  value       = aws_ecr_repository.backend.name
}

output "ecr_repository_url" {
  description = "ECR repository URL for Axoview backend images."
  value       = aws_ecr_repository.backend.repository_url
}

output "github_artifact_publisher_role_arn" {
  description = "IAM role assumed by the artifact publishing workflow."
  value       = aws_iam_role.artifact_publisher.arn
}

output "github_terraform_dev_role_arn" {
  description = "IAM role assumed by the dev infrastructure workflow."
  value       = aws_iam_role.terraform_dev.arn
}

output "github_terraform_prod_role_arn" {
  description = "IAM role assumed by the production/global infrastructure workflow."
  value       = aws_iam_role.terraform_prod.arn
}

output "github_oidc_provider_arn" {
  description = "GitHub Actions OIDC provider used by workflow roles."
  value       = local.github_oidc_provider_arn
}

output "github_dev_deployer_role_arn" {
  description = "Least-privilege IAM role assumed by the dev deployment workflow."
  value       = aws_iam_role.deployer_dev.arn
}

output "github_prod_deployer_role_arn" {
  description = "Least-privilege IAM role assumed by the production deployment workflow."
  value       = aws_iam_role.deployer_prod.arn
}
