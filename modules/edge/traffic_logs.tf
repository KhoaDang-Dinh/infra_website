# Traffic analytics from CloudFront access logs: no application code involved.
#
#   CloudFront standard logging (v2, Parquet) -> S3 <name>-traffic-<account>
#   -> Glue table (partition projection, nothing to crawl) -> Athena workgroup
#   with a per-query scan cap and saved queries (traffic_queries.tf).
#
# What is logged: request time, page/asset path, status, country, referrer,
# user agent, edge location, timing, and the viewer IP (for counting unique
# visitors). Never logged: cookies (the axoview_refresh sign-in cookie travels
# on /api/auth/*) and query strings (the Cognito callback carries a one-time
# code). Raw logs expire after var.traffic_log_retention_days.
#
# Destroy: the bucket is force_destroy (logs keep arriving until the
# distribution is gone), the workgroup is force_destroy, and the log delivery
# resources are plain AWS resources in us-east-1 deleted with the rest.

locals {
  traffic_bucket   = "${var.name}-traffic-${data.aws_caller_identity.current.account_id}"
  traffic_prefix   = "cloudfront"
  traffic_database = replace("${var.name}_traffic", "-", "_")

  # CloudFront v2 field names. Kept out on purpose: cs(Cookie), cs-uri-query,
  # x-forwarded-for, c-port, ssl-*, fle-* and the request/connection IDs.
  traffic_fields = [
    "date",
    "time",
    "x-edge-location",
    "sc-bytes",
    "c-ip",
    "c-country",
    "cs-method",
    "cs(Host)",
    "cs-uri-stem",
    "sc-status",
    "cs(Referer)",
    "cs(User-Agent)",
    "x-edge-result-type",
    "x-edge-response-result-type",
    "cs-protocol",
    "time-taken",
    "time-to-first-byte",
    "sc-content-type",
  ]
}

resource "aws_s3_bucket" "traffic" {
  bucket        = local.traffic_bucket
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "traffic" {
  bucket = aws_s3_bucket.traffic.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "traffic" {
  bucket = aws_s3_bucket.traffic.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "traffic" {
  bucket = aws_s3_bucket.traffic.id

  rule {
    id     = "expire-access-logs"
    status = "Enabled"
    filter {
      prefix = "${local.traffic_prefix}/"
    }
    expiration {
      days = var.traffic_log_retention_days
    }
  }

  rule {
    id     = "expire-athena-results"
    status = "Enabled"
    filter {
      prefix = "athena-results/"
    }
    expiration {
      days = 7
    }
  }
}

# Same-account delivery: CloudWatch Logs' delivery service writes the files.
data "aws_iam_policy_document" "traffic_bucket" {
  statement {
    sid       = "CloudFrontLogDelivery"
    effect    = "Allow"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.traffic.arn}/${local.traffic_prefix}/*"]

    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${data.aws_partition.current.partition}:logs:us-east-1:${data.aws_caller_identity.current.account_id}:delivery-source:*"]
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.traffic.arn, "${aws_s3_bucket.traffic.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "traffic" {
  bucket = aws_s3_bucket.traffic.id
  policy = data.aws_iam_policy_document.traffic_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.traffic]
}

# CloudFront log delivery is configured through CloudWatch Logs in us-east-1;
# the bucket itself stays in this environment's region.
resource "aws_cloudwatch_log_delivery_source" "traffic" {
  provider = aws.us_east_1

  name         = "${var.name}-cloudfront"
  log_type     = "ACCESS_LOGS"
  resource_arn = aws_cloudfront_distribution.this.arn
}

resource "aws_cloudwatch_log_delivery_destination" "traffic" {
  provider = aws.us_east_1

  name          = "${var.name}-traffic-s3"
  output_format = "parquet"

  delivery_destination_configuration {
    destination_resource_arn = aws_s3_bucket.traffic.arn
  }
}

resource "aws_cloudwatch_log_delivery" "traffic" {
  provider = aws.us_east_1

  delivery_source_name     = aws_cloudwatch_log_delivery_source.traffic.name
  delivery_destination_arn = aws_cloudwatch_log_delivery_destination.traffic.arn
  record_fields            = local.traffic_fields

  s3_delivery_configuration {
    # Must match the Glue table's storage.location.template below.
    suffix_path = "${local.traffic_prefix}/{yyyy}/{MM}/{dd}/{HH}"
  }

  depends_on = [aws_s3_bucket_policy.traffic]
}

resource "aws_glue_catalog_database" "traffic" {
  name        = local.traffic_database
  description = "CloudFront access logs for ${var.name} (Athena workgroup ${var.name}-traffic)."
}

resource "aws_glue_catalog_table" "cloudfront" {
  database_name = aws_glue_catalog_database.traffic.name
  name          = "cloudfront_logs"
  table_type    = "EXTERNAL_TABLE"

  # Partitions follow the delivery's {yyyy}/{MM}/{dd}/{HH} path: dt is a date
  # partition written yyyy/MM/dd (the CloudTrail pattern), so a filter such as
  # dt >= '2026/10/01' prunes to those days; hour is UTC.
  parameters = {
    "classification"              = "parquet"
    "projection.enabled"          = "true"
    "projection.dt.type"          = "date"
    "projection.dt.format"        = "yyyy/MM/dd"
    "projection.dt.range"         = "2026/10/01,NOW"
    "projection.dt.interval"      = "1"
    "projection.dt.interval.unit" = "DAYS"
    "projection.hour.type"        = "integer"
    "projection.hour.range"       = "0,23"
    "projection.hour.digits"      = "2"
    "storage.location.template"   = "s3://${aws_s3_bucket.traffic.bucket}/${local.traffic_prefix}/$${dt}/$${hour}/"
  }

  partition_keys {
    name = "dt"
    type = "string"
  }
  partition_keys {
    name = "hour"
    type = "int"
  }

  storage_descriptor {
    location      = "s3://${aws_s3_bucket.traffic.bucket}/${local.traffic_prefix}/"
    input_format  = "org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat"

    ser_de_info {
      serialization_library = "org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe"
    }

    # Parquet column names: the field names with "-" as "_" and the header
    # parentheses dropped (cs(Referer) -> cs_referer). All strings, as CloudFront
    # writes them.
    dynamic "columns" {
      for_each = local.traffic_fields
      content {
        name = lower(replace(replace(replace(columns.value, "(", "_"), ")", ""), "-", "_"))
        type = "string"
      }
    }
  }
}

resource "aws_athena_workgroup" "traffic" {
  name          = "${var.name}-traffic"
  force_destroy = true

  configuration {
    # A runaway query stops at 1 GB scanned (about half a US cent).
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = false
    bytes_scanned_cutoff_per_query     = 1073741824

    result_configuration {
      output_location = "s3://${aws_s3_bucket.traffic.bucket}/athena-results/"

      encryption_configuration {
        encryption_option = "SSE_S3"
      }
    }
  }
}

# Product-event Glue table uses the existing Athena workgroup and database.
# JsonSerDe accepts gzip-compressed newline-delimited JSON records.
resource "aws_glue_catalog_table" "product_events" {
  database_name = aws_glue_catalog_database.traffic.name
  name          = "product_events"
  table_type    = "EXTERNAL_TABLE"
  parameters = {
    "classification"              = "json"
    "projection.enabled"          = "true"
    "projection.dt.type"          = "date"
    "projection.dt.format"        = "yyyy-MM-dd"
    "projection.dt.range"         = "2026-11-13,NOW"
    "projection.dt.interval"      = "1"
    "projection.dt.interval.unit" = "DAYS"
    "projection.hour.type"        = "integer"
    "projection.hour.range"       = "0,23"
    "projection.hour.digits"      = "2"
    "storage.location.template"   = "s3://${var.data_bucket_name}/analytics/events/dt=$${dt}/hour=$${hour}/"
  }
  partition_keys {
    name = "dt"
    type = "string"
  }
  partition_keys {
    name = "hour"
    type = "int"
  }
  storage_descriptor {
    location      = "s3://${var.data_bucket_name}/analytics/events/"
    input_format  = "org.apache.hadoop.mapred.TextInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat"
    ser_de_info {
      serialization_library = "org.openx.data.jsonserde.JsonSerDe"
    }
    columns {
      name = "schema_version"
      type = "int"
    }
    columns {
      name = "received_at"
      type = "string"
    }
    columns {
      name = "session_id"
      type = "string"
    }
    columns {
      name = "event_id"
      type = "string"
    }
    columns {
      name = "event_name"
      type = "string"
    }
  }
}
