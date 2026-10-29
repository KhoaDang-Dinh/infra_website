output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  value = aws_eks_cluster.this.endpoint
}

output "frontend_bucket_name" {
  value = aws_s3_bucket.frontend.bucket
}

output "data_bucket_name" {
  value = aws_s3_bucket.data.bucket
}

output "dynamodb_table_name" {
  value = aws_dynamodb_table.app.name
}

output "cloudfront_distribution_id" {
  value = aws_cloudfront_distribution.this.id
}

output "cloudfront_domain_name" {
  value = aws_cloudfront_distribution.this.domain_name
}

output "public_url" {
  value = "https://${var.domain_name}"
}

output "api_origin_url" {
  value = "https://origin.${var.domain_name}"
}

output "cognito_user_pool_id" {
  value = aws_cognito_user_pool.this.id
}

output "cognito_client_id" {
  value = aws_cognito_user_pool_client.spa.id
}

output "cognito_issuer" {
  value = "https://cognito-idp.${var.aws_region}.amazonaws.com/${aws_cognito_user_pool.this.id}"
}

output "cognito_domain" {
  value = "https://${aws_cognito_user_pool_domain.this.domain}.auth.${var.aws_region}.amazoncognito.com"
}

output "app_pod_identity_role_arn" {
  value = aws_iam_role.app.arn
}

output "release_sha" {
  value = var.release_sha
}

output "traffic_athena_workgroup" {
  description = "Athena workgroup with the saved traffic queries (CloudFront access logs)."
  value       = aws_athena_workgroup.traffic.name
}

output "traffic_logs_bucket" {
  value = aws_s3_bucket.traffic.bucket
}

output "google_sign_in_enabled" {
  description = "True once the shared Secrets Manager secret <project>/google-oauth exists (google_sign_in.tf)."
  value       = local.google_enabled
}

output "google_redirect_uri" {
  description = "Authorized redirect URI for the Google Cloud OAuth client used by Cognito."
  value       = "https://${aws_cognito_user_pool_domain.this.domain}.auth.${var.aws_region}.amazoncognito.com/oauth2/idpresponse"
}

output "mobile_app_config" {
  description = "What the mobile app needs (docs/mobile-app.md); null without a mobile client."
  value = local.mobile_enabled ? {
    api_base_url       = "https://${var.domain_name}"
    cognito_domain     = "https://${aws_cognito_user_pool_domain.this.domain}.auth.${var.aws_region}.amazoncognito.com"
    cognito_client_id  = aws_cognito_user_pool_client.mobile[0].id
    redirect_uri       = local.mobile_redirect_uri
    logout_uri         = local.mobile_logout_uri
    identity_providers = [for p in local.identity_providers : p if p != "COGNITO"]
  } : null
}
