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

module "origin" {
  source = "../../../modules/origin"

  origin_domain   = "origin.dev.${var.root_domain}"
  route53_zone_id = var.route53_zone_id
}

locals {
  deployment_parameters = {
    api_origin_domain   = "origin.dev.${var.root_domain}"
    alb_certificate_arn = module.origin.certificate_arn
  }
}

resource "aws_ssm_parameter" "deployment" {
  for_each = local.deployment_parameters
  name     = "/axoview/dev/deployment/${each.key}"
  type     = "String"
  value    = each.value
}

output "certificate_arn" {
  value = module.origin.certificate_arn
}

output "api_origin_domain" {
  value = "origin.dev.${var.root_domain}"
}
