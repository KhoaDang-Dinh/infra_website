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
