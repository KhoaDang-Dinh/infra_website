locals {
  deployment_parameters = merge({
    eks_cluster_name             = module.cluster.cluster_name
    frontend_bucket              = module.data.frontend_bucket_name
    cloudfront_distribution_id   = module.edge.cloudfront_distribution_id
    public_base_url              = "https://${var.domain_name}"
    api_origin_domain            = "origin.${var.domain_name}"
    data_bucket                  = module.data.data_bucket_name
    dynamodb_table               = module.data.dynamodb_table_name
    cognito_user_pool_id         = module.identity.user_pool_id
    cognito_client_id            = module.identity.spa_client_id
    cognito_issuer               = "https://cognito-idp.${var.aws_region}.amazonaws.com/${module.identity.user_pool_id}"
    cognito_domain               = "https://${module.identity.domain}.auth.${var.aws_region}.amazoncognito.com"
    api_target_group_arn         = module.edge.api_target_group_arn
    vpc_id                       = module.network.vpc_id
    cognito_identity_providers   = join(",", module.identity.identity_providers)
    api_canary_target_group_arn  = module.edge.api_canary_target_group_arn
    api_load_balancer_arn_suffix = module.edge.api_load_balancer_arn_suffix
    canary_follow_latest         = tostring(var.canary_follow_latest)
    }, module.identity.mobile_enabled ? {
    cognito_mobile_client_id    = module.identity.mobile_client_id
    cognito_mobile_redirect_uri = module.identity.mobile_redirect_uri
    } : {}, module.ai.ai_enabled ? {
    ai_bedrock_model_id  = var.ai_model_id
    ai_guardrail_id      = module.ai.guardrail_id
    ai_guardrail_version = module.ai.guardrail_version
    } : {}, module.ai.model_routing_enabled ? {
    # Its presence is what switches model routing on in the API (ai-settings.sh).
    ai_strong_model_id = var.ai_strong_model_id
    } : {}, module.ai.docs_search_enabled ? {
    docs_vector_bucket = module.ai.docs_vector_bucket
    docs_vector_index  = module.ai.docs_vector_index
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
