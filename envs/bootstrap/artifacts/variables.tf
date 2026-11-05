variable "aws_region" {
  description = "AWS region for the artifact bucket and ECR repository."
  type        = string
}

variable "project_name" {
  description = "Short project name used in AWS resource names."
  type        = string
  default     = "axoview"
}

variable "github_repository" {
  description = "GitHub repository allowed to publish artifacts."
  type        = string
  default     = "KhoaDang-Dinh/infra_website"
}

variable "github_oidc_provider_arn" {
  description = "Existing GitHub OIDC provider ARN. Leave null to let this stack create token.actions.githubusercontent.com."
  type        = string
  default     = null
}

variable "github_application_repository" {
  description = "GitHub application repository allowed to deploy the dev application through OIDC."
  type        = string
  default     = "KhoaDang-Dinh/axoview"
}

variable "config_s3_uri" {
  description = "Operator-owned S3 URI (the TF_CONFIG_S3_URI GitHub variable). Bootstrap keeps its state and completion marker under <uri>/bootstrap/; when set, the runner-discovery policy may read the marker."
  type        = string
  default     = null

  validation {
    condition     = var.config_s3_uri == null || can(regex("^s3://[^/]+", var.config_s3_uri))
    error_message = "config_s3_uri must look like s3://bucket or s3://bucket/prefix."
  }
}

variable "github_owner_id" {
  description = "Numeric GitHub account ID of the repository owner. GitHub may put it in the OIDC sub claim (repo:owner@<id>/name@<id>:...)."
  type        = string
  default     = "43160084"
}

variable "github_repository_id" {
  description = "Numeric GitHub ID of github_repository (infra_website)."
  type        = string
  default     = "1405449819"
}

variable "github_application_repository_id" {
  description = "Numeric GitHub ID of github_application_repository (axoview)."
  type        = string
  default     = "1405373020"
}
