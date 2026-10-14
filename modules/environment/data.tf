# Local Zones are opt-in, so this keeps them out: an opted-in Local Zone's name
# (ap-southeast-1-bkk-1a) sorts before the regional AZs and EKS cannot use it.
data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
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
