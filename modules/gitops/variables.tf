variable "name" {
  description = "Resource name prefix: <project>-<environment>."
  type        = string
}

variable "project_name" {
  type    = string
  default = "axoview"
}

variable "aws_region" {
  type = string
}

variable "pod_identity_cluster_name" {
  description = "EKS cluster name, available once the Pod Identity agent runs (associations wait for it)."
  type        = string
}

variable "frontend_bucket_arn" {
  description = "Frontend bucket ARN."
  type        = string
}

variable "cloudfront_distribution_arn" {
  description = "Viewer CloudFront distribution ARN."
  type        = string
}

variable "api_target_group_arn" {
  description = "Stable API target group ARN."
  type        = string
}

variable "api_canary_target_group_arn" {
  description = "Canary API target group ARN."
  type        = string
}
