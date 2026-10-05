output "vpc_id" { value = module.vpc.vpc_id }
output "public_subnet_ids" { value = module.vpc.public_subnets }
output "private_subnet_ids" { value = module.vpc.private_subnets }
output "cluster_name" { value = module.eks.cluster_name }
output "cluster_endpoint" { value = module.eks.cluster_endpoint }
output "data_bucket_name" { value = aws_s3_bucket.data.bucket }
output "dynamodb_table_name" { value = aws_dynamodb_table.app.name }
output "cognito_user_pool_id" { value = aws_cognito_user_pool.app.id }
output "cognito_client_id" { value = aws_cognito_user_pool_client.spa.id }
output "cognito_issuer" {
  value = "https://cognito-idp.${var.aws_region}.amazonaws.com/${aws_cognito_user_pool.app.id}"
}
output "cognito_domain" {
  value = "https://${aws_cognito_user_pool_domain.app.domain}.auth.${var.aws_region}.amazoncognito.com"
}
output "pod_role_arn" { value = aws_iam_role.app_pod.arn }
