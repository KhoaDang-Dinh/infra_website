# Standard Availability Zones only. Once a Local Zone or Wavelength Zone is
# opted in it appears in this list, and its name sorts first
# (ap-southeast-1-bkk-1a < ap-southeast-1a), so slice(names, 0, 2) picked it;
# EKS cannot place a cluster or managed nodes there.
data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }

  exclude_zone_ids = var.eks_unsupported_zone_ids

  lifecycle {
    postcondition {
      condition     = length(self.names) >= 2
      error_message = "EKS needs two standard Availability Zones in ${var.aws_region}; found ${length(self.names)} after excluding Local/Wavelength Zones and eks_unsupported_zone_ids."
    }
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

data "aws_ecr_repository" "backend" {
  name = var.ecr_repository_name
}

data "aws_s3_bucket" "artifacts" {
  bucket = var.artifact_bucket_name
}

data "aws_ec2_managed_prefix_list" "cloudfront_origin" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}
