variable "project_name" {
  type    = string
  default = "axoview"
}

variable "alert_email" {
  description = "Email address the CloudWatch alarms notify (SNS; confirm the subscription email AWS sends). Empty: alarms still change state and show on the dashboard, but notify no one."
  type        = string
  default     = ""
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
