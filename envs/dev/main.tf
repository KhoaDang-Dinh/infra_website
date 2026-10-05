data "aws_route53_zone" "root" {
  name         = var.root_domain
  private_zone = false
}

module "environment" {
  source = "../../modules/environment"

  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }

  project_name = "axoview"
  environment  = "dev"
  aws_region   = var.aws_region
  domain_name  = "dev.${var.root_domain}"

  route53_zone_id    = data.aws_route53_zone.root.zone_id
  deployment_role_arn = var.deployment_role_arn

  vpc_cidr             = "10.40.0.0/16"
  public_subnet_cidrs  = ["10.40.0.0/24", "10.40.1.0/24"]
  private_subnet_cidrs = ["10.40.10.0/24", "10.40.11.0/24"]

  node_instance_types = ["t3.medium"]
  node_capacity_type  = "SPOT"
  node_min_size       = 1
  node_desired_size   = 2
  node_max_size       = 3

  artifact_bucket_name = var.artifact_bucket_name
  ecr_repository_name  = var.ecr_repository_name
  release_sha          = var.release_sha
  kubernetes_version   = var.kubernetes_version

  nat_gateway_enabled         = true
  viewer_allowed_ipv4_cidrs = var.dev_allowed_ipv4_cidrs
}
