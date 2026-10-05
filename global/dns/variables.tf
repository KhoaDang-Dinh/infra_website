variable "aws_region" {
  type = string
}

variable "root_domain" {
  description = "Apex domain registered at the external registrar, for example example.com."
  type        = string
}
