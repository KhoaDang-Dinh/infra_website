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
  description = "Axoview AI chat with Bedrock Nova (modules/ai/ai.tf). GitHub variable PROD_AI_NOVA_ENABLED, as TF_VAR_ai_nova_enabled. Off by default."
  type        = bool
  default     = false
}

variable "cost_anomaly_monitor_arn" {
  description = "Existing Cost Anomaly Detection services monitor to reuse (GitHub variable COST_ANOMALY_MONITOR_ARN). Empty: Terraform creates one; an account allows only one."
  type        = string
  default     = ""
}

variable "ai_model_routing_enabled" {
  description = "Model routing for the assistant (modules/ai/ai.tf, Axoview ADR 0061): harder messages go to Nova Pro. Needs ai_nova_enabled. GitHub variable PROD_AI_MODEL_ROUTING_ENABLED, as TF_VAR_ai_model_routing_enabled. Off by default."
  type        = bool
  default     = false
}

variable "ai_docs_search_enabled" {
  description = "Public docs search: the user manual as an S3 Vectors index (modules/ai/docs_search.tf). GitHub variable PROD_AI_DOCS_SEARCH_ENABLED, as TF_VAR_ai_docs_search_enabled. Off by default."
  type        = bool
  default     = false
}
