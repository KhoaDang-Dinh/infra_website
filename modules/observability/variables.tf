variable "name" {
  description = "Resource name prefix: <project>-<environment>."
  type        = string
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

variable "alert_email" {
  description = "Email address the CloudWatch alarms notify (SNS; confirm the subscription email AWS sends). Empty: alarms still change state and show on the dashboard, but notify no one."
  type        = string
  default     = ""
}

variable "node_min_size" {
  type = number
}

variable "synthetic_checks_enabled" {
  description = "Route 53 health checks of the public site (app shell and /api/config) with alarms. Unreachable from outside while the dev WAF allowlist is ON, so leave it off there."
  type        = bool
  default     = false
}

variable "canary_follow_latest" {
  description = "API canary that follows the latest release (docs/breaking-changes.md): a canary pod always runs the newest master-<sha> build, its weight is a stored setting in SSM, canary alarms abort it, and a clean bake proposes promotion."
  type        = bool
  default     = false
}

variable "canary_param_root" {
  description = "SSM path holding the canary state (edge module)."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name."
  type        = string
}

variable "application_log_group_name" {
  description = "Container Insights application log group."
  type        = string
}

variable "azs" {
  description = "Availability zones in use."
  type        = list(string)
}

variable "nat_count" {
  description = "Number of NAT gateways."
  type        = number
}

variable "nat_gateway_ids" {
  description = "NAT gateway IDs (index = AZ index)."
  type        = list(string)
}

variable "api_load_balancer_arn_suffix" {
  description = "API ALB ARN suffix (CloudWatch dimension)."
  type        = string
}

variable "api_listener_arn" {
  description = "API ALB HTTPS listener ARN (the canary abort Lambda moves its weights)."
  type        = string
}

variable "api_target_group_arn" {
  description = "Stable API target group ARN."
  type        = string
}

variable "api_target_group_arn_suffix" {
  description = "Stable API target group ARN suffix (CloudWatch dimension)."
  type        = string
}

variable "api_canary_target_group_arn" {
  description = "Canary API target group ARN."
  type        = string
}

variable "api_canary_target_group_arn_suffix" {
  description = "Canary API target group ARN suffix (CloudWatch dimension)."
  type        = string
}

variable "ai_enabled" {
  description = "The AI chat pieces exist (ai module)."
  type        = bool
}

variable "docs_search_enabled" {
  description = "Public docs search exists (ai module)."
  type        = bool
}

variable "mcp_tool_calls_alarm_threshold" {
  description = "MCP tool calls per 5 minutes above which the mcp-surge alarm fires (twice in a row). The default is about 5 per second."
  type        = number
  default     = 1500
}

variable "display_utc_offset" {
  description = "The team's time zone as an offset from UTC (+HH:MM): the dashboard's graphs and its release times use it. Keep it equal to DISPLAY_UTC_OFFSET in deploy/k8s/base/release-report.yaml, which stamps the release lines."
  type        = string
  default     = "+07:00"

  validation {
    condition     = can(regex("^[+-][0-9]{2}:[0-9]{2}$", var.display_utc_offset))
    error_message = "display_utc_offset must look like +07:00 or -05:30."
  }
}
