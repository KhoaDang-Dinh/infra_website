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

variable "node_instance_types" {
  description = "EC2 instance types for the EKS node groups. Use types that share an architecture and match node_ami_type."
  type        = list(string)
  default     = ["t4g.medium"]
  nullable    = false

  validation {
    condition     = length(var.node_instance_types) > 0
    error_message = "Choose at least one EKS node instance type."
  }
}

variable "node_ami_type" {
  description = "EKS-optimized AMI type matching the node instance architecture. Null uses the EKS default."
  type        = string
  default     = "AL2023_ARM_64_STANDARD"
}

variable "kubernetes_version" {
  type    = string
  default = "1.36"
}

variable "access_control_mode" {
  description = "ON: only dev_allowed_ipv4_cidrs reach dev CloudFront (WAF allowlist). OFF: the WAF allows everyone, dev is public."
  type        = string
  default     = "ON"

  validation {
    condition     = contains(["ON", "OFF"], upper(var.access_control_mode))
    error_message = "access_control_mode must be ON or OFF."
  }
}

variable "dev_allowed_ipv4_cidrs" {
  description = "Developer/public egress IPv4 CIDRs allowed to reach dev CloudFront when access_control_mode is ON."
  type        = list(string)
  default     = []
}

variable "api_canary_weight" {
  description = "Percent of /api traffic sent to the canary API pod (Apply infrastructure input api_canary_weight, as TF_VAR_api_canary_weight)."
  type        = number
  default     = 0
}

variable "alert_email" {
  description = "Email for CloudWatch alarm notifications (GitHub variable ALERT_EMAIL, as TF_VAR_alert_email). Empty: no notifications."
  type        = string
  default     = ""
}

variable "ai_nova_enabled" {
  description = "Axoview AI chat with Bedrock Nova (modules/ai/ai.tf). GitHub variable DEV_AI_NOVA_ENABLED, as TF_VAR_ai_nova_enabled. Off by default."
  type        = bool
  default     = false
}

variable "ai_model_routing_enabled" {
  description = "Model routing for the assistant (modules/ai/ai.tf, Axoview ADR 0061): harder messages go to Nova Pro. Needs ai_nova_enabled. GitHub variable DEV_AI_MODEL_ROUTING_ENABLED, as TF_VAR_ai_model_routing_enabled. Off by default."
  type        = bool
  default     = false
}

variable "ai_docs_search_enabled" {
  description = "Public docs search: the user manual as an S3 Vectors index (modules/ai/docs_search.tf). GitHub variable DEV_AI_DOCS_SEARCH_ENABLED, as TF_VAR_ai_docs_search_enabled. Off by default."
  type        = bool
  default     = false
}
