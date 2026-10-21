resource "aws_cognito_user_pool" "this" {
  name = local.name

  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]

  password_policy {
    minimum_length                   = 12
    require_lowercase                = true
    require_numbers                  = true
    require_symbols                  = true
    require_uppercase                = true
    temporary_password_validity_days = 7
  }

  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }

  user_pool_add_ons {
    advanced_security_mode = "AUDIT"
  }

  # Account linking for Google sign-in (google_sign_in.tf); absent until then.
  dynamic "lambda_config" {
    for_each = local.google_enabled ? [1] : []
    content {
      pre_sign_up = aws_lambda_function.cognito_pre_signup[0].arn
    }
  }
}

resource "aws_cognito_user_pool_client" "spa" {
  name         = "${local.name}-spa"
  user_pool_id = aws_cognito_user_pool.this.id

  generate_secret = false

  allowed_oauth_flows                  = ["code"]
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = local.identity_providers

  callback_urls = ["https://${var.domain_name}/app/auth/callback"]
  logout_urls   = ["https://${var.domain_name}/"]

  prevent_user_existence_errors = "ENABLED"
  enable_token_revocation       = true

  access_token_validity  = 60
  id_token_validity      = 60
  refresh_token_validity = 30

  token_validity_units {
    access_token  = "minutes"
    id_token      = "minutes"
    refresh_token = "days"
  }

  # The providers above must exist before the client can name them.
  depends_on = [aws_cognito_identity_provider.google]
}

# Mobile app (React Native / Expo; docs/mobile-app.md): a second public client
# of the same pool, so a person has one account and one workspace on web and
# mobile. Authorization code + PKCE in the system browser, returning to the
# app's custom scheme; no client secret (an app cannot keep one). Longer
# refresh tokens than the web client: phones stay signed in. The API accepts
# access tokens from both clients (COGNITO_MOBILE_CLIENT_ID).
locals {
  mobile_enabled      = var.mobile_app_scheme != ""
  mobile_redirect_uri = "${var.mobile_app_scheme}://auth/callback"
  mobile_logout_uri   = "${var.mobile_app_scheme}://auth/logout"
}

resource "aws_cognito_user_pool_client" "mobile" {
  count = local.mobile_enabled ? 1 : 0

  name         = "${local.name}-mobile"
  user_pool_id = aws_cognito_user_pool.this.id

  generate_secret = false

  allowed_oauth_flows                  = ["code"]
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = local.identity_providers

  callback_urls = [local.mobile_redirect_uri]
  logout_urls   = [local.mobile_logout_uri]

  # Refresh with the refresh token only; no username/password flows.
  explicit_auth_flows = ["ALLOW_REFRESH_TOKEN_AUTH"]

  prevent_user_existence_errors = "ENABLED"
  enable_token_revocation       = true

  access_token_validity  = 60
  id_token_validity      = 60
  refresh_token_validity = 90

  token_validity_units {
    access_token  = "minutes"
    id_token      = "minutes"
    refresh_token = "days"
  }

  depends_on = [aws_cognito_identity_provider.google]
}

resource "aws_cognito_user_pool_domain" "this" {
  domain       = "${local.name}-${data.aws_caller_identity.current.account_id}"
  user_pool_id = aws_cognito_user_pool.this.id
}
