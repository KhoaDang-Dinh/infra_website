output "ai_enabled" {
  value = local.ai_enabled
}

output "model_routing_enabled" {
  value = local.ai_routing
}

output "docs_search_enabled" {
  value = local.docs_search_enabled
}

output "guardrail_id" {
  value = local.ai_enabled ? aws_bedrock_guardrail.ai[0].guardrail_id : null
}

output "guardrail_version" {
  value = local.ai_enabled ? aws_bedrock_guardrail_version.ai[0].version : null
}

output "docs_vector_bucket" {
  value = local.docs_search_enabled ? aws_s3vectors_vector_bucket.docs[0].vector_bucket_name : null
}

output "docs_vector_index" {
  value = local.docs_search_enabled ? aws_s3vectors_index.manual[0].index_name : null
}
