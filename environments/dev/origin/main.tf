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

  origin_domain     = "origin.dev.${var.root_domain}"
  route53_zone_id   = var.route53_zone_id
}

output "certificate_arn" {
  value = module.origin.certificate_arn
}
