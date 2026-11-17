# Published by global/dns (Apply infrastructure, target=global). Looked up
# by ID, not by name, so duplicate zones for the domain cannot match twice.
data "aws_ssm_parameter" "route53_zone_id" {
  name = "/axoview/global/route53_zone_id"
}

data "aws_route53_zone" "root" {
  zone_id = nonsensitive(data.aws_ssm_parameter.route53_zone_id.value)

  lifecycle {
    postcondition {
      condition     = trimsuffix(self.name, ".") == var.root_domain
      error_message = "The hosted zone published by global/dns is for ${self.name}, not root_domain ${var.root_domain}. Re-apply target=global with the same ROOT_DOMAIN."
    }
  }
}

# EKS node architecture (node_architecture). x86_64 is the default until every
# Axoview image is published for linux/arm64; arm64 switches to Graviton.
locals {
  node_architecture_defaults = {
    x86_64 = { instance_types = ["t3.medium"], ami_type = "AL2023_x86_64_STANDARD" }
    arm64  = { instance_types = ["t4g.medium"], ami_type = "AL2023_ARM_64_STANDARD" }
  }
  node_instance_types = var.node_instance_types != null ? var.node_instance_types : local.node_architecture_defaults[var.node_architecture].instance_types
  node_ami_type       = coalesce(var.node_ami_type, local.node_architecture_defaults[var.node_architecture].ami_type)
}

module "environment" {
  source = "../../modules/environment"

  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }

  project_name = "axoview"
  environment  = "prod"
  aws_region   = var.aws_region
  domain_name  = var.root_domain

  route53_zone_id     = data.aws_route53_zone.root.zone_id
  deployment_role_arn = var.deployment_role_arn

  vpc_cidr             = "10.50.0.0/16"
  public_subnet_cidrs  = ["10.50.0.0/24", "10.50.1.0/24"]
  private_subnet_cidrs = ["10.50.10.0/24", "10.50.11.0/24"]

  node_instance_types = local.node_instance_types
  node_ami_type       = local.node_ami_type
  node_capacity_type  = "ON_DEMAND"
  node_min_size       = 2
  node_desired_size   = 2
  node_max_size       = 6

  artifact_bucket_name     = var.artifact_bucket_name
  ecr_repository_name      = var.ecr_repository_name
  release_sha              = var.release_sha
  kubernetes_version       = var.kubernetes_version
  api_canary_weight        = var.api_canary_weight
  alert_email              = var.alert_email
  ai_nova_enabled          = var.ai_nova_enabled
  ai_model_routing_enabled = var.ai_model_routing_enabled
  ai_docs_search_enabled   = var.ai_docs_search_enabled
  synthetic_checks_enabled = true
  cost_controls_enabled    = true # account-wide budgets and anomaly detection (dev shares the account)
  cost_anomaly_monitor_arn = var.cost_anomaly_monitor_arn
  mobile_app_scheme        = "axoview" # mobile app sign-in returns to axoview://auth/callback

  nat_gateway_enabled   = true
  nat_gateway_per_az    = true # survives an AZ failure (docs/observability.md)
  canary_follow_latest  = true # canary runs every new master build (docs/breaking-changes.md)
  viewer_access_control = "NONE"
}
