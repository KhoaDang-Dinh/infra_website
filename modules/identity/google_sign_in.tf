# "Continue with Google" through Cognito.
#
# Turned on by the shared Secrets Manager secret axoview/google-oauth,
#   {"client_id": "....apps.googleusercontent.com", "client_secret": "GOCSPX-..."}
# which Apply infrastructure writes from the GitHub secrets GOOGLE_OAUTH_CLIENT_ID
# and GOOGLE_OAUTH_CLIENT_SECRET (.github/scripts/terraform/foundation.sh) before any
# environment is planned. One Google Cloud OAuth client ("Web application")
# serves dev and prod: it lists each environment's google_redirect_uri output
# (https://<cognito domain>/oauth2/idpresponse). Without the secret, the plan
# has no Google resources. The secret value is
# copied into the identity provider, so it is also in Terraform state (the
# private, encrypted state bucket).
#
# A pre sign-up Lambda links a Google sign-in to an existing email + password
# account with the same verified address (lambda/cognito_pre_signup.py).

locals {
  google_secret_name = "${var.project_name}/google-oauth"

  # ListSecrets filters by name prefix; keep only the exact name.
  google_enabled = contains(tolist(data.aws_secretsmanager_secrets.google.names), local.google_secret_name)

  google_oauth = local.google_enabled ? try(jsondecode(data.aws_secretsmanager_secret_version.google[0].secret_string), {}) : null

  # Every sign-in method on the app client, also published to the app
  # (SSM cognito_identity_providers) so it shows one button per provider.
  identity_providers = concat(["COGNITO"], local.google_enabled ? ["Google"] : [])
}

data "aws_secretsmanager_secrets" "google" {
  filter {
    name   = "name"
    values = [local.google_secret_name]
  }
}

data "aws_secretsmanager_secret_version" "google" {
  count     = local.google_enabled ? 1 : 0
  secret_id = local.google_secret_name
}

resource "aws_cognito_identity_provider" "google" {
  count = local.google_enabled ? 1 : 0

  user_pool_id  = aws_cognito_user_pool.this.id
  provider_name = "Google"
  provider_type = "Google"

  provider_details = {
    client_id        = try(local.google_oauth.client_id, "")
    client_secret    = try(local.google_oauth.client_secret, "")
    authorize_scopes = "openid email profile"
  }

  attribute_mapping = {
    username       = "sub"
    email          = "email"
    email_verified = "email_verified"
    name           = "name"
  }

  lifecycle {
    precondition {
      condition     = try(local.google_oauth.client_id, "") != "" && try(local.google_oauth.client_secret, "") != ""
      error_message = "Secret ${local.google_secret_name} must be JSON with client_id and client_secret."
    }
  }
}

# --- Account linking (pre sign-up trigger) ----------------------------------

data "archive_file" "cognito_pre_signup" {
  type        = "zip"
  source_file = "${path.module}/lambda/cognito_pre_signup.py"
  output_path = "${path.module}/.build/cognito_pre_signup.zip"
}

resource "aws_iam_role" "cognito_pre_signup" {
  count = local.google_enabled ? 1 : 0

  name = "${var.name}-cognito-pre-signup"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "cognito_pre_signup" {
  count = local.google_enabled ? 1 : 0

  name = "${var.name}-cognito-pre-signup"
  role = aws_iam_role.cognito_pre_signup[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "FindAndLinkUsers"
        Effect   = "Allow"
        Action   = ["cognito-idp:ListUsers", "cognito-idp:AdminLinkProviderForUser"]
        Resource = aws_cognito_user_pool.this.arn
      },
      {
        Sid      = "WriteOwnLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.cognito_pre_signup[0].arn}:*"
      },
    ]
  })
}

# Created here, not by Lambda on first run, so a destroy removes it too.
resource "aws_cloudwatch_log_group" "cognito_pre_signup" {
  count = local.google_enabled ? 1 : 0

  name              = "/aws/lambda/${var.name}-cognito-pre-signup"
  retention_in_days = 14
}

resource "aws_lambda_function" "cognito_pre_signup" {
  count = local.google_enabled ? 1 : 0

  function_name    = "${var.name}-cognito-pre-signup"
  role             = aws_iam_role.cognito_pre_signup[0].arn
  runtime          = "python3.13"
  handler          = "cognito_pre_signup.handler"
  filename         = data.archive_file.cognito_pre_signup.output_path
  source_code_hash = data.archive_file.cognito_pre_signup.output_base64sha256
  timeout          = 5
  memory_size      = 128

  environment {
    variables = {
      PROVIDERS = join(",", [for p in local.identity_providers : p if p != "COGNITO"])
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.cognito_pre_signup[0].name
  }
}

resource "aws_lambda_permission" "cognito_pre_signup" {
  count = local.google_enabled ? 1 : 0

  statement_id  = "AllowCognitoInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.cognito_pre_signup[0].function_name
  principal     = "cognito-idp.amazonaws.com"
  source_arn    = aws_cognito_user_pool.this.arn
}
