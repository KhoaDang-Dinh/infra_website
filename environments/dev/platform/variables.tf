variable "aws_region" {
  type    = string
  default = "ap-southeast-1"
}

variable "azs" {
  type = list(string)
}

variable "root_domain" {
  type = string
}

variable "cognito_domain_prefix" {
  type = string
}

variable "github_deploy_role_arn" {
  type = string
}
