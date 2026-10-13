variable "aws_region" {
  description = "AWS region for the artifact bucket and ECR repository."
  type        = string
}

variable "project_name" {
  description = "Short project name used in AWS resource names."
  type        = string
  default     = "axoview"
}

variable "github_repository" {
  description = "GitHub repository allowed to publish artifacts."
  type        = string
  default     = "KhoaDang-Dinh/infra_website"
}

variable "github_oidc_provider_arn" {
  description = "Existing GitHub OIDC provider ARN. Leave null to let this stack create token.actions.githubusercontent.com."
  type        = string
  default     = null
}

variable "github_application_repository" {
  description = "GitHub application repository allowed to deploy the dev application through OIDC."
  type        = string
  default     = "KhoaDang-Dinh/axoview"
}

variable "root_domain" {
  description = "Root DNS domain used by the global and environment stacks."
  type        = string
}

variable "dev_allowed_ipv4_cidrs" {
  description = "IPv4 CIDRs allowed to reach the dev CloudFront distribution."
  type        = list(string)

  validation {
    condition     = length(var.dev_allowed_ipv4_cidrs) > 0
    error_message = "dev_allowed_ipv4_cidrs must contain at least one CIDR."
  }
}
