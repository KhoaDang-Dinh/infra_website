variable "name" {
  description = "Resource name prefix: <project>-<environment>."
  type        = string
}

variable "aws_region" {
  type = string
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

variable "nat_gateway_enabled" {
  type    = bool
  default = true
}

variable "nat_gateway_per_az" {
  description = "One NAT gateway per AZ (survives an AZ failure, about $47/month more each) instead of one shared NAT gateway."
  type        = bool
  default     = false
}
