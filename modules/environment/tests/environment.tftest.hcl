# Plans the whole environment (every module, wired as main.tf wires them) with
# mocked AWS and checks what it publishes to the cluster: the deployment
# settings in SSM that argocd-bootstrap.sh reads.
# Runs are mocked applies (nothing is created): computed values are then known
# in Terraform as well as OpenTofu.
# Run from modules/environment: tofu init -backend=false && tofu test

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["ap-southeast-1a", "ap-southeast-1b", "ap-southeast-1c"] }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
  # Values the provider validates as ARNs when other resources reference them.
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:ap-southeast-1:123456789012:mock" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::mock" }
  }
  mock_resource "aws_acm_certificate" {
    defaults = { arn = "arn:aws:acm:ap-southeast-1:123456789012:certificate/mock" }
  }
  mock_resource "aws_lb" {
    defaults = { arn = "arn:aws:elasticloadbalancing:ap-southeast-1:123456789012:loadbalancer/app/mock/1" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:ap-southeast-1:123456789012:targetgroup/mock/1" }
  }
  mock_resource "aws_cloudfront_distribution" {
    defaults = { arn = "arn:aws:cloudfront::123456789012:distribution/EMOCK" }
  }
  mock_resource "aws_cloudfront_function" {
    defaults = { arn = "arn:aws:cloudfront::123456789012:function/mock" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0" }
  }
  mock_resource "aws_s3vectors_index" {
    defaults = { index_arn = "arn:aws:s3vectors:ap-southeast-1:123456789012:bucket/axoview-dev-docs/index/manual" }
  }
  mock_resource "aws_bedrock_guardrail" {
    defaults = { guardrail_arn = "arn:aws:bedrock:ap-southeast-1:123456789012:guardrail/abc123", guardrail_id = "abc123" }
  }
}

mock_provider "aws" {
  alias = "us_east_1"

  mock_resource "aws_acm_certificate" {
    defaults = { arn = "arn:aws:acm:us-east-1:123456789012:certificate/mock" }
  }
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:us-east-1:123456789012:mock" }
  }
  mock_resource "aws_cloudwatch_log_delivery_destination" {
    defaults = { arn = "arn:aws:logs:us-east-1:123456789012:delivery-destination:mock" }
  }
}

mock_provider "archive" {}

variables {
  environment          = "dev"
  aws_region           = "ap-southeast-1"
  domain_name          = "dev.example.com"
  route53_zone_id      = "Z0000000000000"
  vpc_cidr             = "10.20.0.0/16"
  public_subnet_cidrs  = ["10.20.0.0/24", "10.20.1.0/24"]
  private_subnet_cidrs = ["10.20.10.0/24", "10.20.11.0/24"]
  node_instance_types  = ["t3.medium"]
  node_min_size        = 1
  node_desired_size    = 2
  node_max_size        = 3
  artifact_bucket_name = "axoview-artifacts"
  ecr_repository_name  = "axoview-backend"
  deployment_role_arn  = "arn:aws:iam::123456789012:role/deployer"
}

run "docs_settings_off_by_default" {
  command = apply

  assert {
    condition     = length([for key in keys(aws_ssm_parameter.deployment) : key if startswith(key, "docs_") || startswith(key, "ai_")]) == 0
    error_message = "With AI and docs search unset there must be no AI or docs SSM settings."
  }

  assert {
    condition     = aws_ssm_parameter.deployment["eks_cluster_name"].value == "axoview-dev" && aws_ssm_parameter.deployment["public_base_url"].value == "https://dev.example.com"
    error_message = "The bootstrap reads the cluster and site from SSM."
  }
}

run "docs_settings_published_when_on" {
  command = apply

  variables {
    ai_docs_search_enabled = true
  }

  assert {
    condition = (
      aws_ssm_parameter.deployment["docs_vector_bucket"].value == "axoview-dev-docs" &&
      aws_ssm_parameter.deployment["docs_vector_index"].value == "manual" &&
      aws_ssm_parameter.deployment["ai_embed_model_id"].value == "cohere.embed-multilingual-v3"
    )
    error_message = "The bootstrap reads the index and model from SSM."
  }
}

run "ai_settings_published_when_on" {
  command = apply

  variables {
    ai_nova_enabled = true
  }

  assert {
    condition = (
      aws_ssm_parameter.deployment["ai_bedrock_model_id"].value == "apac.amazon.nova-lite-v1:0" &&
      aws_ssm_parameter.deployment["ai_guardrail_id"].value == "abc123"
    )
    error_message = "The bootstrap reads the model and guardrail from SSM."
  }
}
