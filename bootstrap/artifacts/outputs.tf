output "artifact_bucket_name" {
  description = "Private S3 bucket containing immutable application releases."
  value       = aws_s3_bucket.artifacts.bucket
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
  description = "IAM role assumed by the infra_website GitHub Actions workflow."
  value       = aws_iam_role.artifact_publisher.arn
}

output "github_oidc_provider_arn" {
  description = "GitHub Actions OIDC provider used by the publisher role."
  value       = local.github_oidc_provider_arn
}
