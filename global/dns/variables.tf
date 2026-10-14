variable "aws_region" {
  type = string
}

variable "root_domain" {
  description = "Apex domain registered at the external registrar, for example example.com."
  type        = string
}

variable "existing_zone_id" {
  description = "ID of a public hosted zone for root_domain that already exists outside Terraform. When set, this stack uses it instead of creating one. Apply infrastructure detects it automatically."
  type        = string
  default     = null
}
