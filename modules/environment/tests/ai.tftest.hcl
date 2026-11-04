# Plans modules/environment with mocked AWS and checks the Axoview AI pieces
# (ai.tf, the app table's TTL): off by default, and when on, one grant limited
# to the configured Nova model and the Terraform-managed guardrail.
# Runs are mocked applies (nothing is created): computed values such as the
# guardrail ARN are then known in Terraform as well as OpenTofu.
# Run from modules/environment: terraform init -backend=false && terraform test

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

run "off_by_default" {
  command = apply

  assert {
    condition     = length(aws_bedrock_guardrail.ai) == 0 && length(aws_iam_role_policy.app_ai) == 0
    error_message = "With ai_nova_enabled unset there must be no guardrail and no Bedrock grant."
  }
}

run "table_ttl_on_expires_at" {
  command = apply

  # AI conversations and quota counters expire through this; one ttl block only.
  assert {
    condition     = one(aws_dynamodb_table.app.ttl).attribute_name == "expiresAt" && one(aws_dynamodb_table.app.ttl).enabled
    error_message = "The app table must expire rows on expiresAt."
  }
}

run "profile_model_is_scoped_to_the_profile" {
  command = apply

  variables {
    ai_nova_enabled = true
  }

  assert {
    condition     = length(aws_bedrock_guardrail.ai) == 1 && length(aws_bedrock_guardrail_version.ai) == 1
    error_message = "Enabling AI must create the guardrail and a published version."
  }

  assert {
    condition = (
      [for s in jsondecode(aws_iam_role_policy.app_ai[0].policy).Statement : s.Sid] ==
      ["InvokeNovaProfile", "InvokeNovaThroughProfile", "ApplyGuardrail"]
    )
    error_message = "The default APAC profile needs exactly: the profile, the model through that profile, the guardrail."
  }

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role_policy.app_ai[0].policy).Statement :
      s.Sid != "InvokeNovaThroughProfile" || (
        s.Resource == "arn:aws:bedrock:*::foundation-model/amazon.nova-lite-v1:0" &&
        s.Condition.StringEquals["bedrock:InferenceProfileArn"] == "arn:aws:bedrock:ap-southeast-1:123456789012:inference-profile/apac.amazon.nova-lite-v1:0"
      )
    ])
    error_message = "The foundation model may only be invoked through the configured inference profile."
  }

  assert {
    condition = alltrue(flatten([
      for s in jsondecode(aws_iam_role_policy.app_ai[0].policy).Statement : [
        for r in flatten([s.Resource]) : r != "*" && !endswith(r, "guardrail/*")
      ]
    ]))
    error_message = "No Bedrock statement may use a wildcard resource or every guardrail."
  }
}

run "in_region_model_gets_one_invoke_statement" {
  command = apply

  variables {
    ai_nova_enabled = true
    ai_model_id     = "amazon.nova-micro-v1:0"
  }

  assert {
    condition = (
      [for s in jsondecode(aws_iam_role_policy.app_ai[0].policy).Statement : s.Sid] == ["InvokeNova", "ApplyGuardrail"] &&
      jsondecode(aws_iam_role_policy.app_ai[0].policy).Statement[0].Resource == "arn:aws:bedrock:ap-southeast-1::foundation-model/amazon.nova-micro-v1:0"
    )
    error_message = "An in-region model id must be granted on that model in this region only."
  }
}

run "rejects_models_other_than_nova" {
  command = plan

  variables {
    ai_nova_enabled = true
    ai_model_id     = "anthropic.claude-3-haiku-20240307-v1:0"
  }

  expect_failures = [var.ai_model_id]
}

# --- Public docs search (docs_search.tf) ----------------------------------------

run "docs_search_off_by_default" {
  command = apply

  assert {
    condition = (
      length(aws_s3vectors_index.manual) == 0 && length(aws_iam_role.docs_indexer) == 0 &&
      length(aws_iam_role_policy.app_docs_search) == 0 &&
      length([for key in keys(aws_ssm_parameter.deployment) : key if startswith(key, "docs_")]) == 0
    )
    error_message = "With ai_docs_search_enabled unset there must be no index, no indexer role, no API grant and no docs SSM settings."
  }
}

run "docs_search_is_query_only_for_the_api" {
  command = apply

  variables {
    ai_docs_search_enabled = true
  }

  assert {
    condition = (
      aws_s3vectors_index.manual[0].dimension == 1024 && aws_s3vectors_index.manual[0].distance_metric == "cosine" &&
      aws_s3vectors_vector_bucket.docs[0].vector_bucket_name == "axoview-dev-docs"
    )
    error_message = "The index must match Cohere Embed v3 (1024 floats, cosine) in the environment's docs bucket."
  }

  assert {
    condition = (
      jsondecode(aws_iam_role_policy.app_docs_search[0].policy).Statement[0].Action == ["s3vectors:QueryVectors", "s3vectors:GetVectors"] &&
      jsondecode(aws_iam_role_policy.app_docs_search[0].policy).Statement[0].Resource == "arn:aws:s3vectors:ap-southeast-1:123456789012:bucket/axoview-dev-docs/index/manual" &&
      jsondecode(aws_iam_role_policy.app_docs_search[0].policy).Statement[1].Resource == "arn:aws:bedrock:ap-southeast-1::foundation-model/cohere.embed-multilingual-v3"
    )
    error_message = "The API may only query the docs index and embed with the configured model."
  }

  assert {
    condition = alltrue(flatten([
      for policy in [aws_iam_role_policy.app_docs_search[0].policy, aws_iam_role_policy.docs_indexer[0].policy] : [
        for statement in jsondecode(policy).Statement : [for resource in flatten([statement.Resource]) : resource != "*"]
      ]
    ]))
    error_message = "No docs search statement may use a wildcard resource."
  }

  assert {
    condition = (
      aws_eks_pod_identity_association.docs_indexer[0].service_account == "axoview-docs-indexer" &&
      contains(jsondecode(aws_iam_role_policy.docs_indexer[0].policy).Statement[0].Action, "s3vectors:PutVectors")
    )
    error_message = "Only the docs-index Job's service account gets the role that writes the index."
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

run "rejects_embedding_models_of_another_size" {
  command = plan

  variables {
    ai_docs_search_enabled = true
    ai_embed_model_id      = "amazon.titan-embed-text-v2:0"
  }

  expect_failures = [var.ai_embed_model_id]
}
