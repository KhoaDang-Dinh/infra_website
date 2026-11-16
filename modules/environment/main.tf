# One environment (dev or prod), composed from the functional modules in
# modules/. Each module owns one concern; this file only wires their outputs
# together. The settings the cluster's workloads read (ssm.tf) and the outputs
# the env roots print (outputs.tf) are assembled here.
#
#   network         VPC, subnets, NAT, gateway endpoints
#   cluster         EKS, nodes, add-ons, Container Insights log groups
#   data            frontend and data buckets, app table, the API pods' role
#   edge            ALB, CloudFront, WAF, certificates, DNS, canary weight,
#                   CloudFront traffic logs and Athena queries
#   gitops          Pod Identity roles of the in-cluster GitOps workloads
#   identity        Cognito, Google sign-in
#   ai              Bedrock guardrail and grants, public docs search vectors
#   observability   alarms, metric filters, dashboard, synthetic checks,
#                   canary abort guard
#   cost            budgets and cost anomaly alerts
#
# The resources used to live in this module directly; moved.tf carries their
# state to the new addresses, so nothing is replaced.

locals {
  name = "${var.project_name}-${var.environment}"
}

module "network" {
  source = "../network"

  name                 = local.name
  aws_region           = var.aws_region
  vpc_cidr             = var.vpc_cidr
  public_subnet_cidrs  = var.public_subnet_cidrs
  private_subnet_cidrs = var.private_subnet_cidrs
  nat_gateway_enabled  = var.nat_gateway_enabled
  nat_gateway_per_az   = var.nat_gateway_per_az
}

module "cluster" {
  source = "../cluster"

  name                           = local.name
  deployment_role_arn            = var.deployment_role_arn
  kubernetes_version             = var.kubernetes_version
  node_instance_types            = var.node_instance_types
  node_ami_type                  = var.node_ami_type
  node_capacity_type             = var.node_capacity_type
  node_min_size                  = var.node_min_size
  node_desired_size              = var.node_desired_size
  node_max_size                  = var.node_max_size
  public_subnet_ids              = module.network.public_subnet_ids
  private_subnet_ids             = module.network.private_subnet_ids
  azs                            = module.network.azs
  zone_reserve_enabled           = var.environment == "prod"
  application_log_retention_days = var.application_log_retention_days
  platform_log_retention_days    = var.platform_log_retention_days
}

module "data" {
  source = "../data"

  name                      = local.name
  pod_identity_cluster_name = module.cluster.pod_identity_cluster_name
}

module "edge" {
  source = "../edge"

  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }

  name                                 = local.name
  project_name                         = var.project_name
  environment                          = var.environment
  domain_name                          = var.domain_name
  route53_zone_id                      = var.route53_zone_id
  viewer_access_control                = var.viewer_access_control
  viewer_allowed_ipv4_cidrs            = var.viewer_allowed_ipv4_cidrs
  api_canary_weight                    = var.api_canary_weight
  canary_follow_latest                 = var.canary_follow_latest
  traffic_log_retention_days           = var.traffic_log_retention_days
  vpc_id                               = module.network.vpc_id
  public_subnet_ids                    = module.network.public_subnet_ids
  cluster_security_group_id            = module.cluster.cluster_security_group_id
  data_bucket_name                     = module.data.data_bucket_name
  frontend_bucket_id                   = module.data.frontend_bucket_id
  frontend_bucket_arn                  = module.data.frontend_bucket_arn
  frontend_bucket_regional_domain_name = module.data.frontend_bucket_regional_domain_name
}

module "gitops" {
  source = "../gitops"

  name                        = local.name
  project_name                = var.project_name
  aws_region                  = var.aws_region
  pod_identity_cluster_name   = module.cluster.pod_identity_cluster_name
  frontend_bucket_arn         = module.data.frontend_bucket_arn
  cloudfront_distribution_arn = module.edge.cloudfront_distribution_arn
  api_target_group_arn        = module.edge.api_target_group_arn
  api_canary_target_group_arn = module.edge.api_canary_target_group_arn
}

module "identity" {
  source = "../identity"

  name              = local.name
  project_name      = var.project_name
  domain_name       = var.domain_name
  mobile_app_scheme = var.mobile_app_scheme
  app_role_name     = module.data.app_role_name
}

module "ai" {
  source = "../ai"

  name                      = local.name
  aws_region                = var.aws_region
  ai_nova_enabled           = var.ai_nova_enabled
  ai_model_id               = var.ai_model_id
  ai_model_routing_enabled  = var.ai_model_routing_enabled
  ai_strong_model_id        = var.ai_strong_model_id
  ai_docs_search_enabled    = var.ai_docs_search_enabled
  ai_embed_model_id         = var.ai_embed_model_id
  app_role_name             = module.data.app_role_name
  pod_identity_cluster_name = module.cluster.pod_identity_cluster_name
}

module "observability" {
  source = "../observability"

  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }

  name                               = local.name
  environment                        = var.environment
  aws_region                         = var.aws_region
  domain_name                        = var.domain_name
  alert_email                        = var.alert_email
  node_min_size                      = var.node_min_size
  synthetic_checks_enabled           = var.synthetic_checks_enabled
  canary_follow_latest               = var.canary_follow_latest
  canary_param_root                  = module.edge.canary_param_root
  cluster_name                       = module.cluster.cluster_name
  application_log_group_name         = module.cluster.application_log_group_name
  azs                                = module.network.azs
  nat_count                          = module.network.nat_count
  nat_gateway_ids                    = module.network.nat_gateway_ids
  api_load_balancer_arn_suffix       = module.edge.api_load_balancer_arn_suffix
  api_listener_arn                   = module.edge.api_listener_arn
  api_target_group_arn               = module.edge.api_target_group_arn
  api_target_group_arn_suffix        = module.edge.api_target_group_arn_suffix
  api_canary_target_group_arn        = module.edge.api_canary_target_group_arn
  api_canary_target_group_arn_suffix = module.edge.api_canary_target_group_arn_suffix
  ai_enabled                         = module.ai.ai_enabled
  docs_search_enabled                = module.ai.docs_search_enabled
}

module "cost" {
  source = "../cost"

  project_name               = var.project_name
  alert_email                = var.alert_email
  cost_controls_enabled      = var.cost_controls_enabled
  monthly_budget_usd         = var.monthly_budget_usd
  bedrock_monthly_budget_usd = var.bedrock_monthly_budget_usd
  cost_anomaly_monitor_arn   = var.cost_anomaly_monitor_arn
}
