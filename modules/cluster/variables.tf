variable "name" {
  description = "Resource name prefix: <project>-<environment>."
  type        = string
}

variable "deployment_role_arn" {
  description = "Branch-scoped GitHub role granted EKS admin access."
  type        = string
}

variable "kubernetes_version" {
  type    = string
  default = "1.36"
}

variable "node_instance_types" {
  type = list(string)
}

variable "node_ami_type" {
  description = "EKS-optimized AMI type for the node groups. Null uses the EKS default."
  type        = string
  default     = null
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

variable "public_subnet_ids" {
  description = "Public subnets, one per AZ."
  type        = list(string)
}

variable "private_subnet_ids" {
  description = "Private subnets, one per AZ."
  type        = list(string)
}

variable "application_log_retention_days" {
  description = "Days CloudWatch keeps the cluster's application logs (API, Argo CD, jobs). One of CloudWatch's allowed values."
  type        = number
  default     = 30

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365], var.application_log_retention_days)
    error_message = "application_log_retention_days must be one of 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365."
  }
}

variable "platform_log_retention_days" {
  description = "Days CloudWatch keeps the cluster's node, data-plane and performance log events (metrics derived from them are kept by CloudWatch Metrics regardless)."
  type        = number
  default     = 7

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90], var.platform_log_retention_days)
    error_message = "platform_log_retention_days must be one of 1, 3, 5, 7, 14, 30, 60, 90."
  }
}

variable "azs" {
  description = "Availability zones of the private subnets, in the same order."
  type        = list(string)
  default     = []
}

variable "zone_reserve_enabled" {
  description = "Keep one on-demand node pinned to each zone, so one zone can fail (prod)."
  type        = bool
  default     = false
}

