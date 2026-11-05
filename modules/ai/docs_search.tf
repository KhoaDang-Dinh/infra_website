# --- Public docs search: the Axoview user manual as vectors ---------------------
# Opt-in per environment (ai_docs_search_enabled, default off). When on: an
# S3 Vectors bucket and index holding one vector per manual section (Cohere
# Embed Multilingual v3, 1024 floats, cosine), a Pod Identity role for the
# docs-index Job that writes it after each release, and query-only access for
# the API, which serves the manual to the assistant and to MCP clients (Axoview
# docs/ai/rag.md, docs/ai/mcp.md).
#
# Everything in the index is public documentation: keys are section ids,
# metadata is { audience, hash }, and no text is stored (the API ships the
# corpus). It is rebuilt from the image on every release, so the bucket can be
# destroyed with its contents.
#
# Cohere models come through AWS Marketplace: before the first index run,
# open Bedrock > Model access (or call the model once from the console) in this
# account and region, or the Job logs reason=AccessDeniedException and the API
# keeps keyword-only search.

locals {
  docs_search_enabled = var.ai_docs_search_enabled
  pod_identity_trust = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
  embed_model_arn = "arn:${data.aws_partition.current.partition}:bedrock:${var.aws_region}::foundation-model/${var.ai_embed_model_id}"
}

resource "aws_s3vectors_vector_bucket" "docs" {
  count = local.docs_search_enabled ? 1 : 0

  vector_bucket_name = "${var.name}-docs"
  force_destroy      = true
}

resource "aws_s3vectors_index" "manual" {
  count = local.docs_search_enabled ? 1 : 0

  vector_bucket_name = aws_s3vectors_vector_bucket.docs[0].vector_bucket_name
  index_name         = "manual"
  data_type          = "float32"
  dimension          = 1024
  distance_metric    = "cosine"
}

# The API: query only. GetVectors is required for the audience filter and for
# returning metadata (S3 Vectors QueryVectors permissions).
resource "aws_iam_role_policy" "app_docs_search" {
  count = local.docs_search_enabled ? 1 : 0

  name = "${var.name}-app-docs-search"
  role = var.app_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "QueryDocsIndex"
        Effect   = "Allow"
        Action   = ["s3vectors:QueryVectors", "s3vectors:GetVectors"]
        Resource = aws_s3vectors_index.manual[0].index_arn
      },
      {
        Sid      = "EmbedQuestions"
        Effect   = "Allow"
        Action   = ["bedrock:InvokeModel"]
        Resource = local.embed_model_arn
      },
    ]
  })
}

# The docs-index PostSync Job (deploy/k8s/base/docs-index.yaml): writes the
# index from the manual in the API image it runs.
resource "aws_iam_role" "docs_indexer" {
  count = local.docs_search_enabled ? 1 : 0

  name               = "${var.name}-docs-indexer"
  assume_role_policy = local.pod_identity_trust
}

resource "aws_iam_role_policy" "docs_indexer" {
  count = local.docs_search_enabled ? 1 : 0

  name = "${var.name}-docs-index"
  role = aws_iam_role.docs_indexer[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "WriteDocsIndex"
        Effect = "Allow"
        Action = [
          "s3vectors:ListVectors", "s3vectors:GetVectors", "s3vectors:PutVectors", "s3vectors:DeleteVectors"
        ]
        Resource = aws_s3vectors_index.manual[0].index_arn
      },
      {
        Sid      = "EmbedSections"
        Effect   = "Allow"
        Action   = ["bedrock:InvokeModel"]
        Resource = local.embed_model_arn
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "docs_indexer" {
  count = local.docs_search_enabled ? 1 : 0

  cluster_name    = var.pod_identity_cluster_name
  namespace       = "axoview"
  service_account = "axoview-docs-indexer"
  role_arn        = aws_iam_role.docs_indexer[0].arn
}
