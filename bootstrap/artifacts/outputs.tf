output "artifact_bucket_name" {
  description = "Private S3 bucket containing immutable application releases."
  value       = aws_s3_bucket.artifacts.bucket
}

output "terraform_state_bucket_name" {
  description = "Versioned S3 bucket used by the dev/prod Terraform backends."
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

output "ecr_frontend_repository_url" {
  description = "ECR repository URL for Axoview frontend images."
  value       = aws_ecr_repository.frontend.repository_url
}

output "gitops_secret_names" {
  description = "Secrets Manager secrets to put the Argo CD deploy keys into (docs/gitops.md)."
  value       = { for k, v in aws_secretsmanager_secret.gitops : k => v.name }
}

output "image_publisher_role_arn" {
  description = "IAM role the axoview runner assumes to push release images (also in SSM /axoview/bootstrap/image_publisher_role_arn)."
  value       = aws_iam_role.artifact_publisher.arn
}

output "github_terraform_dev_role_arn" {
  description = "IAM role assumed by the dev infrastructure workflow."
  value       = aws_iam_role.terraform_dev.arn
}

output "github_terraform_prod_role_arn" {
  description = "IAM role assumed by the production infrastructure workflow."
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

output "bootstrap_parameter_prefix" {
  description = "SSM prefix used by self-hosted runners to discover generated bootstrap values."
  value       = "/${var.project_name}/bootstrap"
}

output "runner_discovery_policy_arn" {
  description = "Attach this read-only policy to the EC2 runner role after privileged bootstrap is complete."
  value       = aws_iam_policy.runner_discovery.arn
}
