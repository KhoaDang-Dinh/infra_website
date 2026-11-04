locals {
  deployment_parameters = merge({
    eks_cluster_name             = aws_eks_cluster.this.name
    frontend_bucket              = aws_s3_bucket.frontend.bucket
    cloudfront_distribution_id   = aws_cloudfront_distribution.this.id
    public_base_url              = "https://${var.domain_name}"
    api_origin_domain            = "origin.${var.domain_name}"
    data_bucket                  = aws_s3_bucket.data.bucket
    dynamodb_table               = aws_dynamodb_table.app.name
    cognito_user_pool_id         = aws_cognito_user_pool.this.id
    cognito_client_id            = aws_cognito_user_pool_client.spa.id
    cognito_issuer               = "https://cognito-idp.${var.aws_region}.amazonaws.com/${aws_cognito_user_pool.this.id}"
    cognito_domain               = "https://${aws_cognito_user_pool_domain.this.domain}.auth.${var.aws_region}.amazoncognito.com"
    api_target_group_arn         = aws_lb_target_group.api_pods.arn
    vpc_id                       = aws_vpc.this.id
    cognito_identity_providers   = join(",", local.identity_providers)
    api_canary_target_group_arn  = aws_lb_target_group.api_canary.arn
    api_load_balancer_arn_suffix = aws_lb.api.arn_suffix
    canary_follow_latest         = tostring(var.canary_follow_latest)
    }, local.mobile_enabled ? {
    cognito_mobile_client_id    = aws_cognito_user_pool_client.mobile[0].id
    cognito_mobile_redirect_uri = local.mobile_redirect_uri
    } : {}, local.ai_enabled ? {
    ai_bedrock_model_id  = var.ai_model_id
    ai_guardrail_id      = aws_bedrock_guardrail.ai[0].guardrail_id
    ai_guardrail_version = aws_bedrock_guardrail_version.ai[0].version
    } : {}, local.docs_search_enabled ? {
    docs_vector_bucket = aws_s3vectors_vector_bucket.docs[0].vector_bucket_name
    docs_vector_index  = aws_s3vectors_index.manual[0].index_name
    ai_embed_model_id  = var.ai_embed_model_id
  } : {})
}

resource "aws_ssm_parameter" "deployment" {
  for_each = local.deployment_parameters

  name  = "/${var.project_name}/${var.environment}/deployment/${each.key}"
  type  = "String"
  value = each.value

  tags = {
    Environment = var.environment
    Project     = var.project_name
    Contract    = "deployment"
  }
}
