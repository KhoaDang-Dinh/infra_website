terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.59, < 7.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "axoview"
      Environment = "dev"
      ManagedBy   = "terraform"
    }
  }
}

module "platform" {
  source = "../../../modules/platform"

  name        = "axoview"
  environment = "dev"
  aws_region  = var.aws_region

  vpc_cidr        = "10.20.0.0/16"
  azs             = var.azs
  public_subnets  = ["10.20.0.0/20", "10.20.16.0/20"]
  private_subnets = ["10.20.32.0/20", "10.20.48.0/20"]

  single_nat_gateway = true

  node_instance_types = ["t3.large"]
  node_min_size        = 2
  node_desired_size    = 2
  node_max_size        = 4

  public_base_url        = "https://dev.${var.root_domain}"
  cognito_domain_prefix  = var.cognito_domain_prefix
  github_deploy_role_arn = var.github_deploy_role_arn
}

locals {
  deployment_parameters = {
    eks_cluster_name     = module.platform.cluster_name
    data_bucket          = module.platform.data_bucket_name
    dynamodb_table       = module.platform.dynamodb_table_name
    cognito_user_pool_id = module.platform.cognito_user_pool_id
    cognito_client_id    = module.platform.cognito_client_id
    cognito_issuer       = module.platform.cognito_issuer
    public_base_url      = "https://dev.${var.root_domain}"
  }
}

resource "aws_ssm_parameter" "deployment" {
  for_each = local.deployment_parameters
  name     = "/axoview/dev/deployment/${each.key}"
  type     = "String"
  value    = each.value
}

output "platform" {
  value = {
    cluster_name         = module.platform.cluster_name
    data_bucket_name     = module.platform.data_bucket_name
    dynamodb_table_name  = module.platform.dynamodb_table_name
    cognito_user_pool_id = module.platform.cognito_user_pool_id
    cognito_client_id    = module.platform.cognito_client_id
    cognito_issuer       = module.platform.cognito_issuer
    cognito_domain       = module.platform.cognito_domain
    pod_role_arn         = module.platform.pod_role_arn
    public_base_url      = "https://dev.${var.root_domain}"
  }
}
