output "cluster_name" {
  value = module.cluster.cluster_name
}

output "cluster_endpoint" {
  value = module.cluster.cluster_endpoint
}

output "frontend_bucket_name" {
  value = module.data.frontend_bucket_name
}

output "data_bucket_name" {
  value = module.data.data_bucket_name
}

output "dynamodb_table_name" {
  value = module.data.dynamodb_table_name
}

output "cloudfront_distribution_id" {
  value = module.edge.cloudfront_distribution_id
}

output "cloudfront_domain_name" {
  value = module.edge.cloudfront_domain_name
}

output "public_url" {
  value = "https://${var.domain_name}"
}

output "api_origin_url" {
  value = "https://origin.${var.domain_name}"
}

output "cognito_user_pool_id" {
  value = module.identity.user_pool_id
}

output "cognito_client_id" {
  value = module.identity.spa_client_id
}

output "cognito_issuer" {
  value = "https://cognito-idp.${var.aws_region}.amazonaws.com/${module.identity.user_pool_id}"
}

output "cognito_domain" {
  value = "https://${module.identity.domain}.auth.${var.aws_region}.amazoncognito.com"
}

output "app_pod_identity_role_arn" {
  value = module.data.app_role_arn
}

output "release_sha" {
  value = var.release_sha
}

output "traffic_athena_workgroup" {
  description = "Athena workgroup with the saved traffic queries (CloudFront access logs)."
  value       = module.edge.traffic_athena_workgroup
}

output "traffic_logs_bucket" {
  value = module.edge.traffic_logs_bucket
}

output "google_sign_in_enabled" {
  description = "True once the shared Secrets Manager secret <project>/google-oauth exists (google_sign_in.tf)."
  value       = module.identity.google_enabled
}

output "google_redirect_uri" {
  description = "Authorized redirect URI for the Google Cloud OAuth client used by Cognito."
  value       = "https://${module.identity.domain}.auth.${var.aws_region}.amazoncognito.com/oauth2/idpresponse"
}

output "mobile_app_config" {
  description = "What the mobile app needs (docs/mobile-app.md); null without a mobile client."
  value = module.identity.mobile_enabled ? {
    api_base_url       = "https://${var.domain_name}"
    cognito_domain     = "https://${module.identity.domain}.auth.${var.aws_region}.amazoncognito.com"
    cognito_client_id  = module.identity.mobile_client_id
    redirect_uri       = module.identity.mobile_redirect_uri
    logout_uri         = module.identity.mobile_logout_uri
    identity_providers = [for p in module.identity.identity_providers : p if p != "COGNITO"]
  } : null
}
