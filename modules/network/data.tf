# Local Zones are opt-in, so this keeps them out: an opted-in Local Zone's name
# (ap-southeast-1-bkk-1a) sorts before the regional AZs and EKS cannot use it.
data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}
