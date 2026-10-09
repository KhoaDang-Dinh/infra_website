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
}

provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"
}

module "edge" {
  source = "../../../modules/edge"

  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }

  name              = "axoview"
  environment       = "dev"
  public_domain     = "dev.${var.root_domain}"
  route53_zone_id   = var.route53_zone_id
  api_origin_domain = "origin.dev.${var.root_domain}"
}

locals {
  deployment_parameters = {
    frontend_bucket             = module.edge.frontend_bucket_name
    cloudfront_distribution_id = module.edge.cloudfront_distribution_id
  }
}

resource "aws_ssm_parameter" "deployment" {
  for_each = local.deployment_parameters
  name     = "/axoview/dev/deployment/${each.key}"
  type     = "String"
  value    = each.value
}

output "edge" {
  value = {
    frontend_bucket_name       = module.edge.frontend_bucket_name
    cloudfront_distribution_id = module.edge.cloudfront_distribution_id
    cloudfront_domain_name     = module.edge.cloudfront_domain_name
  }
}
