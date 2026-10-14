variable "project_name" {
  type    = string
  default = "axoview"
}

variable "environment" {
  type = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be dev or prod."
  }
}

variable "aws_region" {
  type = string
}

variable "domain_name" {
  description = "Public application hostname for this environment."
  type        = string
}

variable "route53_zone_id" {
  description = "Public Route 53 hosted zone containing domain_name."
  type        = string
}

variable "vpc_cidr" {
  type = string
}

variable "public_subnet_cidrs" {
  type = list(string)

  validation {
    condition     = length(var.public_subnet_cidrs) == 2
    error_message = "Exactly two public subnet CIDRs are required."
  }
}

variable "private_subnet_cidrs" {
  type = list(string)

  validation {
    condition     = length(var.private_subnet_cidrs) == 2
    error_message = "Exactly two private subnet CIDRs are required."
  }
}

variable "node_instance_types" {
  type = list(string)
}

variable "node_capacity_type" {
  type    = string
  default = "ON_DEMAND"
}

variable "node_min_size" {
  type = number
}

variable "node_desired_size" {
  type = number
}

variable "node_max_size" {
  type = number
}

variable "artifact_bucket_name" {
  type = string
}

variable "ecr_repository_name" {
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

variable "nat_gateway_enabled" {
  type    = bool
  default = true
}

variable "deployment_role_arn" {
  description = "Branch-scoped GitHub role granted EKS admin access."
  type        = string
}

variable "viewer_allowed_ipv4_cidrs" {
  description = "Optional CloudFront viewer IPv4 allowlist. When non-empty, all other viewers are blocked by WAF."
  type        = list(string)
  default     = []
}

variable "eks_unsupported_zone_ids" {
  description = "Availability Zone IDs where the EKS control plane cannot be placed. Zone IDs (not names) are the same in every account."
  type        = list(string)
  default     = ["use1-az3", "usw1-az2", "cac1-az3"]
}
