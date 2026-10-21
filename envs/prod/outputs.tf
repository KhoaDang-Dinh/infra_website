output "cluster_name" {
  value = module.environment.cluster_name
}

output "frontend_bucket_name" {
  value = module.environment.frontend_bucket_name
}

output "data_bucket_name" {
  value = module.environment.data_bucket_name
}

output "dynamodb_table_name" {
  value = module.environment.dynamodb_table_name
}

output "cloudfront_distribution_id" {
  value = module.environment.cloudfront_distribution_id
}

output "public_url" {
  value = module.environment.public_url
}

output "api_origin_url" {
  value = module.environment.api_origin_url
}

output "cognito_user_pool_id" {
  value = module.environment.cognito_user_pool_id
}

output "cognito_client_id" {
  value = module.environment.cognito_client_id
}

output "cognito_issuer" {
  value = module.environment.cognito_issuer
}

output "cognito_domain" {
  value = module.environment.cognito_domain
}

output "release_sha" {
  value = module.environment.release_sha
}

output "traffic_athena_workgroup" {
  value = module.environment.traffic_athena_workgroup
}

output "traffic_logs_bucket" {
  value = module.environment.traffic_logs_bucket
}

output "google_sign_in_enabled" {
  value = module.environment.google_sign_in_enabled
}

output "google_redirect_uri" {
  value = module.environment.google_redirect_uri
}

output "mobile_app_config" {
  description = "Settings for the mobile app's build (docs/mobile-app.md)."
  value       = module.environment.mobile_app_config
}
