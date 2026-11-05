terraform {
  required_version = ">= 1.7.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.24, < 7.0"
    }
  }

  backend "s3" {}
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "axoview"
      Environment = "prod"
      ManagedBy   = "terraform"
      Repository  = "KhoaDang-Dinh/infra_website"
    }
  }
}

provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  default_tags {
    tags = {
      Project     = "axoview"
      Environment = "prod"
      ManagedBy   = "terraform"
      Repository  = "KhoaDang-Dinh/infra_website"
    }
  }
}
