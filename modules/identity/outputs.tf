output "user_pool_id" {
  value = aws_cognito_user_pool.this.id
}

output "spa_client_id" {
  value = aws_cognito_user_pool_client.spa.id
}

output "mobile_client_id" {
  value = local.mobile_enabled ? aws_cognito_user_pool_client.mobile[0].id : null
}

output "domain" {
  value = aws_cognito_user_pool_domain.this.domain
}

output "google_enabled" {
  description = "True once the shared Secrets Manager secret <project>/google-oauth exists (google_sign_in.tf)."
  value       = local.google_enabled
}

output "identity_providers" {
  value = local.identity_providers
}

output "mobile_enabled" {
  value = local.mobile_enabled
}

output "mobile_redirect_uri" {
  value = local.mobile_redirect_uri
}

output "mobile_logout_uri" {
  value = local.mobile_logout_uri
}
