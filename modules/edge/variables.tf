variable "name" {
  description = "Resource name prefix: <project>-<environment>."
  type        = string
}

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

variable "domain_name" {
  description = "Public application hostname for this environment."
  type        = string
}

variable "route53_zone_id" {
  description = "Public Route 53 hosted zone containing domain_name."
  type        = string
}

variable "viewer_access_control" {
  description = <<-EOT
    CloudFront viewer access. NONE: no WAF. ON: a WAF lets in only
    viewer_allowed_ipv4_cidrs and blocks everyone else. OFF: the same WAF stays
    attached but allows everyone. ON and OFF switch the WAF's default action
    only, so changing between them never deletes or recreates it.
  EOT
  type        = string
  default     = "NONE"

  validation {
    condition     = contains(["NONE", "ON", "OFF"], var.viewer_access_control)
    error_message = "viewer_access_control must be NONE, ON or OFF."
  }
}

variable "viewer_allowed_ipv4_cidrs" {
  description = "IPv4 CIDRs allowed through the WAF while viewer_access_control is ON."
  type        = list(string)
  default     = []
}

variable "api_canary_weight" {
  description = "Percent of /api traffic the ALB sends to the canary target group (docs/breaking-changes.md). 0 sends none; 100 sends all of it."
  type        = number
  default     = 0

  validation {
    condition     = var.api_canary_weight >= 0 && var.api_canary_weight <= 100 && floor(var.api_canary_weight) == var.api_canary_weight
    error_message = "api_canary_weight must be a whole number from 0 to 100."
  }
}

variable "canary_follow_latest" {
  description = "API canary that follows the latest release (docs/breaking-changes.md): a canary pod always runs the newest master-<sha> build, its weight is a stored setting in SSM, canary alarms abort it, and a clean bake proposes promotion."
  type        = bool
  default     = false
}

variable "traffic_log_retention_days" {
  description = "Days to keep raw CloudFront access logs (they include viewer IPs) in the traffic bucket."
  type        = number
  default     = 90
}

variable "vpc_id" {
  description = "VPC of the environment."
  type        = string
}

variable "public_subnet_ids" {
  description = "Public subnets, one per AZ."
  type        = list(string)
}

variable "cluster_security_group_id" {
  description = "EKS cluster security group (the API pods); the ALB may reach them on the API port."
  type        = string
}

variable "frontend_bucket_id" {
  description = "Frontend bucket name."
  type        = string
}

variable "frontend_bucket_arn" {
  description = "Frontend bucket ARN."
  type        = string
}

variable "frontend_bucket_regional_domain_name" {
  description = "Frontend bucket regional domain (the CloudFront S3 origin)."
  type        = string
}

variable "data_bucket_name" {
  description = "Private S3 data bucket for opt-in product events."
  type        = string
}
