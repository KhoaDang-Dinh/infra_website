# Plans modules/data with mocked AWS.
# Run from modules/data: tofu init -backend=false && tofu test

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::mock" }
  }
}

variables {
  name                      = "axoview-dev"
  pod_identity_cluster_name = "axoview-dev"
}

run "table_ttl_on_expires_at" {
  command = apply

  # AI conversations and quota counters expire through this; one ttl block only.
  assert {
    condition     = one(aws_dynamodb_table.app.ttl).attribute_name == "expiresAt" && one(aws_dynamodb_table.app.ttl).enabled
    error_message = "The app table must expire rows on expiresAt."
  }
}
