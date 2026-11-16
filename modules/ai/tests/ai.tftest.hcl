# Plans modules/ai with mocked AWS and checks the Axoview AI pieces (ai.tf,
# docs_search.tf): off by default, and when on, grants limited to the configured
# Nova model, the Terraform-managed guardrail and the docs index.
# Runs are mocked applies (nothing is created): computed values such as the
# guardrail ARN are then known in Terraform as well as OpenTofu.
# Run from modules/ai: tofu init -backend=false && tofu test

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  # Values the provider validates as ARNs when other resources reference them.
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_s3vectors_index" {
    defaults = { index_arn = "arn:aws:s3vectors:ap-southeast-1:123456789012:bucket/axoview-dev-docs/index/manual" }
  }
  mock_resource "aws_bedrock_guardrail" {
    defaults = { guardrail_arn = "arn:aws:bedrock:ap-southeast-1:123456789012:guardrail/abc123", guardrail_id = "abc123" }
  }
}

variables {
  name                      = "axoview-dev"
  aws_region                = "ap-southeast-1"
  app_role_name             = "axoview-dev-app"
  pod_identity_cluster_name = "axoview-dev"
}

run "off_by_default" {
  command = apply

  assert {
    condition     = length(aws_bedrock_guardrail.ai) == 0 && length(aws_iam_role_policy.app_ai) == 0
    error_message = "With ai_nova_enabled unset there must be no guardrail and no Bedrock grant."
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
      output.docs_vector_bucket == null && output.docs_vector_index == null
    )
    error_message = "With ai_docs_search_enabled unset there must be no index, no indexer role, no API grant and no docs settings."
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
    condition     = output.docs_vector_bucket == "axoview-dev-docs" && output.docs_vector_index == "manual"
    error_message = "The environment publishes the index to the bootstrap (SSM) from these outputs."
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
