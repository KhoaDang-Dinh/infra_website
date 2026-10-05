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
  description = "Shared immutable artifact bucket created by bootstrap."
  type        = string
}

variable "ecr_repository_name" {
  description = "Shared immutable Axoview backend ECR repository."
  type        = string
}

variable "release_sha" {
  description = "Immutable Axoview Git SHA promoted into this environment."
  type        = string
  default     = ""
}

variable "kubernetes_version" {
  description = "EKS Kubernetes minor version. Keep explicit and upgrade intentionally."
  type        = string
  default     = "1.34"
}

variable "nat_gateway_enabled" {
  description = "Create one NAT gateway for private-node egress. Set false only if all required endpoints are supplied separately."
  type        = bool
  default     = true
}
