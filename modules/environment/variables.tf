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
  description = "Axoview AI chat with Amazon Bedrock Nova (ai.tf): a guardrail, the API's Bedrock grant and its model settings. Off by default; the app keeps its mock preview until this is on."
  type        = bool
  default     = false
}

variable "ai_model_id" {
  description = "Nova text model for AI chat: amazon.nova-{micro,lite,pro}-v1:0 or its cross-region inference profile. ap-southeast-1 has no in-region Nova Lite, so the default is the APAC profile."
  type        = string
  default     = "apac.amazon.nova-lite-v1:0"

  validation {
    condition     = can(regex("^(?:(?:us|eu|apac|ca|jp|au)\\.)?amazon\\.nova-(?:micro|lite|pro)-v1:0$", var.ai_model_id))
    error_message = "ai_model_id must be an Amazon Nova text model (amazon.nova-lite-v1:0) or its inference profile (apac.amazon.nova-lite-v1:0); the API accepts only these."
  }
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

variable "synthetic_checks_enabled" {
  description = "Route 53 health checks of the public site (app shell and /api/config) with alarms. Unreachable from outside while the dev WAF allowlist is ON, so leave it off there."
  type        = bool
  default     = false
}

variable "cost_controls_enabled" {
  description = "Account-wide AWS Budgets and Cost Anomaly Detection (cost.tf). Dev and prod share one AWS account, so enable this in one environment only (prod)."
  type        = bool
  default     = false
}

variable "monthly_budget_usd" {
  description = "Account-wide monthly cost budget in USD (cost.tf): email at 80% of actual and 100% of forecast."
  type        = number
  default     = 600
}

variable "bedrock_monthly_budget_usd" {
  description = "Monthly budget in USD for Amazon Bedrock alone (AI chat, guardrail, embeddings): email at 50% and 100% of actual."
  type        = number
  default     = 25
}

variable "cost_anomaly_monitor_arn" {
  description = "Existing Cost Anomaly Detection monitor to subscribe to. Empty: create an AWS-services monitor. An account can hold only one services monitor, so set this if the account already has one (Cost Explorer > Cost Anomaly Detection)."
  type        = string
  default     = ""
}

variable "ai_docs_search_enabled" {
  description = "Public docs search (docs_search.tf): an S3 Vectors index of the Axoview user manual, the docs-index Job's role and the API's query grant. Off by default; the API then searches the manual by keyword only."
  type        = bool
  default     = false
}

variable "ai_embed_model_id" {
  description = "Embedding model for docs search. Cohere Embed v3 (1024 dimensions, the index's size); multilingual by default so questions in the app's other languages match the English manual. Titan Text Embeddings V2 is not offered in ap-southeast-1."
  type        = string
  default     = "cohere.embed-multilingual-v3"

  validation {
    condition     = contains(["cohere.embed-multilingual-v3", "cohere.embed-english-v3"], var.ai_embed_model_id)
    error_message = "ai_embed_model_id must be cohere.embed-multilingual-v3 or cohere.embed-english-v3 (1024-dimension models the index is built for)."
  }
}
