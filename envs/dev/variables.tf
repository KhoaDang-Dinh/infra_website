variable "aws_region" {
  type = string
}

variable "root_domain" {
  type = string
}

variable "artifact_bucket_name" {
  type = string
}

variable "ecr_repository_name" {
  type = string
}

variable "deployment_role_arn" {
  type = string
}

variable "release_sha" {
  type    = string
  default = ""
}

variable "kubernetes_version" {
  type    = string
  default = "1.36"
}

variable "dev_allowed_ipv4_cidrs" {
  description = "Developer/public egress IPv4 CIDRs allowed to reach dev CloudFront."
  type        = list(string)

  validation {
    condition     = length(var.dev_allowed_ipv4_cidrs) > 0
    error_message = "dev_allowed_ipv4_cidrs must contain at least one CIDR so dev is not publicly exposed."
  }
}
