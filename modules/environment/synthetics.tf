# --- Synthetic checks: the site as users reach it ---------------------------------
# The other alarms watch the ALB and the pods. These watch what a visitor gets
# through CloudFront: the app shell from S3 and the API's /api/config, checked
# every 30 seconds from several AWS locations outside this VPC. They catch
# failures in CloudFront, S3, DNS or certificates that the ALB alarms cannot see.
#
# Route 53 health check metrics exist only in us-east-1, so the alarms and their
# SNS topic live there. Off while the dev WAF allowlist is ON (the checkers would
# be blocked); on for prod (synthetic_checks_enabled).

locals {
  synthetic_checks = var.synthetic_checks_enabled ? {
    app = { path = "/app", match = "<title>Axoview</title>", what = "the app shell (CloudFront + S3 frontend)" }
    api = { path = "/api/config", match = "\"authMode\"", what = "the API through CloudFront (/api/config)" }
  } : {}
}

resource "aws_route53_health_check" "site" {
  for_each = local.synthetic_checks

  fqdn              = var.domain_name
  port              = 443
  type              = "HTTPS_STR_MATCH"
  resource_path     = each.value.path
  search_string     = each.value.match
  request_interval  = 30
  failure_threshold = 3
  enable_sni        = true

  tags = { Name = "${local.name}-site-${each.key}" }
}

resource "aws_sns_topic" "alerts_us_east_1" {
  count    = length(local.synthetic_checks) > 0 ? 1 : 0
  provider = aws.us_east_1

  name = "${local.name}-alerts-global"
}

resource "aws_sns_topic_subscription" "alerts_us_east_1_email" {
  count    = length(local.synthetic_checks) > 0 && var.alert_email != "" ? 1 : 0
  provider = aws.us_east_1

  topic_arn = aws_sns_topic.alerts_us_east_1[0].arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_metric_alarm" "site" {
  for_each = local.synthetic_checks
  provider = aws.us_east_1

  alarm_name        = "${local.name}-site-${each.key}-down"
  alarm_description = "Route 53 health checkers cannot load ${each.value.what} at https://${var.domain_name}${each.value.path} (or the response lacks ${each.value.match}). Visitors are likely affected. Check CloudFront, the frontend publish job and the API (dashboard ${aws_eks_cluster.this.name}-observability)."
  namespace         = "AWS/Route53"
  metric_name       = "HealthCheckStatus"
  dimensions        = { HealthCheckId = aws_route53_health_check.site[each.key].id }
  statistic         = "Minimum"
  period            = 60

  evaluation_periods  = 2
  datapoints_to_alarm = 2
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_actions       = aws_sns_topic.alerts_us_east_1[*].arn
  ok_actions          = aws_sns_topic.alerts_us_east_1[*].arn
}
