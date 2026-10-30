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

variable "traffic_log_retention_days" {
  description = "Days to keep raw CloudFront access logs (they include viewer IPs) in the traffic bucket."
  type        = number
  default     = 90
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

variable "nat_gateway_per_az" {
  description = "One NAT gateway per AZ (survives an AZ failure, about $47/month more each) instead of one shared NAT gateway."
  type        = bool
  default     = false
}

variable "alert_email" {
  description = "Email address the CloudWatch alarms notify (SNS; confirm the subscription email AWS sends). Empty: alarms still change state and show on the dashboard, but notify no one."
  type        = string
  default     = ""
}

variable "canary_follow_latest" {
  description = "API canary that follows the latest release (docs/breaking-changes.md): a canary pod always runs the newest master-<sha> build, its weight is a stored setting in SSM, canary alarms abort it, and a clean bake proposes promotion."
  type        = bool
  default     = false
}

variable "mobile_app_scheme" {
  description = "Custom URL scheme of the mobile app (e.g. axoview). Creates a Cognito app client for it, returning to <scheme>://auth/callback. Empty: no mobile client."
  type        = string
  default     = ""

  validation {
    condition     = var.mobile_app_scheme == "" || (can(regex("^[a-z][a-z0-9+.-]{1,31}$", var.mobile_app_scheme)) && !contains(["http", "https", "javascript", "data", "file"], var.mobile_app_scheme))
    error_message = "mobile_app_scheme must be a lower-case URL scheme such as axoview, and not http(s), javascript, data or file."
  }
}

variable "ai_nova_enabled" {
  description = "Grant the Axoview API Pod Identity permission to invoke approved Nova model. Keep false in prod until reviewed."
  type        = bool
  default     = false
}

variable "ai_nova_model_id" {
  description = "Allowlisted Bedrock Nova model identifier (region must support this model)."
  type        = string
  default     = "amazon.nova-lite-v1:0"

  validation {
    condition     = contains(["amazon.nova-micro-v1:0", "amazon.nova-lite-v1:0", "amazon.nova-pro-v1:0"], var.ai_nova_model_id)
    error_message = "Only the approved Nova v1 text model identifiers are permitted."
  }
}

variable "ai_guardrail_id" {
  description = "Existing approved Bedrock Guardrail ID for ApplyGuardrail; empty disables IAM grant."
  type        = string
  default     = ""

  validation {
    condition     = var.ai_guardrail_id == "" || can(regex("^[a-z0-9]{1,64}$", var.ai_guardrail_id))
    error_message = "ai_guardrail_id must be an existing guardrail ID."
  }
}
