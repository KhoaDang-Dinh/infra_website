# Sharing a diagram by email (axoview ADR 0057): the API finds the account
# with that verified email in this pool (ListUsers with an exact email or sub
# filter, src/cognitoDirectory.js). Read-only, this pool only. The API already
# gets the pool id as COGNITO_USER_POOL_ID (argocd-bootstrap config).
resource "aws_iam_role_policy" "app_user_lookup" {
  name = "${var.name}-app-user-lookup"
  role = var.app_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "FindAccountByEmail"
      Effect   = "Allow"
      Action   = ["cognito-idp:ListUsers"]
      Resource = aws_cognito_user_pool.this.arn
    }]
  })
}
