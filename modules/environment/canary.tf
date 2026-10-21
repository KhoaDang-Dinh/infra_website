# API canary that follows the latest release (var.canary_follow_latest; prod).
# docs/breaking-changes.md, "Canary that follows the latest release".
#
#   weight    stored setting: the % of /api the listener sends to the canary.
#             Written by Apply infrastructure (api_canary_weight) and by the
#             abort Lambda; Terraform only creates it and reads it.
#   image     the release the canary pod serves, written by the Prod canary
#             workflow once the pod is healthy (its change time starts the bake)
#   aborted   the release an alarm aborted, so it is never proposed
#   promoted  the release the workflow last proposed for promotion
#   failed    a release whose canary pod never turned healthy (not retried)
#
# Terraform ignores later changes to every value: they are runtime state.

locals {
  canary_auto        = var.canary_follow_latest
  canary_param_names = ["weight", "image", "aborted", "promoted", "failed"]
  canary_param_root  = "/${var.project_name}/${var.environment}/canary"
}

resource "aws_ssm_parameter" "canary" {
  for_each = local.canary_auto ? toset(local.canary_param_names) : toset([])

  name           = "${local.canary_param_root}/${each.key}"
  type           = "String"
  insecure_value = each.key == "weight" ? "0" : "-"

  tags = {
    Environment = var.environment
    Project     = var.project_name
    Contract    = "canary"
  }

  lifecycle {
    ignore_changes = [insecure_value]
  }
}

# The live weight, read at plan time (deferred on the apply that creates it).
data "aws_ssm_parameter" "canary_weight" {
  count = local.canary_auto ? 1 : 0
  name  = aws_ssm_parameter.canary["weight"].name

  depends_on = [aws_ssm_parameter.canary]
}

locals {
  # The listener's canary weight: the stored setting in follow-latest mode,
  # else the per-run input (var.api_canary_weight). Clamped, so a bad stored
  # value can only mean "no traffic" or "all traffic", never a failed plan.
  api_canary_weight = local.canary_auto ? min(100, max(0, floor(tonumber(
    try(data.aws_ssm_parameter.canary_weight[0].insecure_value, "0")
  )))) : var.api_canary_weight
}

# --- Alarms that abort the canary ---------------------------------------------
# Each compares the canary target group with the stable one, so a slow or
# failing dependency that hurts both versions alike does not abort anything.

locals {
  canary_alarm_actions = local.canary_auto ? [aws_sns_topic.alerts.arn, aws_lambda_function.canary_abort[0].arn] : []
  canary_dims          = { LoadBalancer = aws_lb.api.arn_suffix, TargetGroup = aws_lb_target_group.api_canary.arn_suffix }
  stable_dims          = { LoadBalancer = aws_lb.api.arn_suffix, TargetGroup = aws_lb_target_group.api_pods.arn_suffix }
}

resource "aws_cloudwatch_metric_alarm" "canary_errors" {
  count = local.canary_auto ? 1 : 0

  alarm_name          = "${local.name}-canary-errors"
  alarm_description   = "The canary's 5xx rate is over 2 percentage points above the stable pods' in 3 of 5 minutes (minutes with at least 10 canary requests). Aborts the canary: all /api traffic back to stable."
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 2
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.canary_alarm_actions
  ok_actions          = [aws_sns_topic.alerts.arn]

  metric_query {
    id          = "gap"
    expression  = "IF(FILL(creq, 0) >= 10, 100 * FILL(c5xx, 0) / creq - IF(FILL(sreq, 0) > 0, 100 * FILL(s5xx, 0) / sreq, 0), 0)"
    label       = "canary 5xx % minus stable 5xx %"
    return_data = true
  }

  dynamic "metric_query" {
    for_each = {
      creq = { metric = "RequestCount", dims = local.canary_dims }
      c5xx = { metric = "HTTPCode_Target_5XX_Count", dims = local.canary_dims }
      sreq = { metric = "RequestCount", dims = local.stable_dims }
      s5xx = { metric = "HTTPCode_Target_5XX_Count", dims = local.stable_dims }
    }
    content {
      id = metric_query.key
      metric {
        namespace   = "AWS/ApplicationELB"
        metric_name = metric_query.value.metric
        dimensions  = metric_query.value.dims
        stat        = "Sum"
        period      = 60
      }
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "canary_latency" {
  count = local.canary_auto ? 1 : 0

  alarm_name          = "${local.name}-canary-latency"
  alarm_description   = "The canary's p95 response time is over 1 second and over twice the stable pods' for 5 minutes. Aborts the canary."
  evaluation_periods  = 5
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.canary_alarm_actions
  ok_actions          = [aws_sns_topic.alerts.arn]

  metric_query {
    id          = "slow"
    expression  = "IF(FILL(cp95, 0) > 1 AND FILL(cp95, 0) > 2 * FILL(sp95, 0), 1, 0)"
    label       = "canary p95 > 1 s and > 2x stable"
    return_data = true
  }

  dynamic "metric_query" {
    for_each = { cp95 = local.canary_dims, sp95 = local.stable_dims }
    content {
      id = metric_query.key
      metric {
        namespace   = "AWS/ApplicationELB"
        metric_name = "TargetResponseTime"
        dimensions  = metric_query.value
        stat        = "p95"
        period      = 60
      }
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "canary_unhealthy" {
  count = local.canary_auto ? 1 : 0

  alarm_name          = "${local.name}-canary-no-healthy-pod"
  alarm_description   = "Requests are routed to the canary while it has no healthy pod, for 2 minutes. Aborts the canary."
  evaluation_periods  = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.canary_alarm_actions
  ok_actions          = [aws_sns_topic.alerts.arn]

  metric_query {
    id          = "orphaned"
    expression  = "IF(FILL(creq, 0) > 0 AND FILL(chealthy, 0) < 1, 1, 0)"
    label       = "requests with no healthy canary pod"
    return_data = true
  }

  metric_query {
    id = "creq"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "RequestCount"
      dimensions  = local.canary_dims
      stat        = "Sum"
      period      = 60
    }
  }

  metric_query {
    id = "chealthy"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HealthyHostCount"
      dimensions  = local.canary_dims
      stat        = "Minimum"
      period      = 60
    }
  }
}

# --- Abort Lambda ----------------------------------------------------------------

data "archive_file" "canary_abort" {
  type        = "zip"
  source_file = "${path.module}/lambda/canary_abort.py"
  output_path = "${path.module}/.build/canary_abort.zip"
}

resource "aws_iam_role" "canary_abort" {
  count = local.canary_auto ? 1 : 0
  name  = "${local.name}-canary-abort"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "canary_abort" {
  count = local.canary_auto ? 1 : 0
  name  = "${local.name}-canary-abort"
  role  = aws_iam_role.canary_abort[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.canary_abort[0].arn}:*"
      },
      {
        Sid      = "ReadListener"
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:DescribeListeners"]
        Resource = "*"
      },
      {
        Sid      = "MoveTrafficToStable"
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:ModifyListener"]
        Resource = aws_lb_listener.https.arn
      },
      {
        Sid      = "CanaryState"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:PutParameter"]
        Resource = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${local.canary_param_root}/*"
      },
      {
        Sid      = "Notify"
        Effect   = "Allow"
        Action   = ["sns:Publish"]
        Resource = aws_sns_topic.alerts.arn
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "canary_abort" {
  count             = local.canary_auto ? 1 : 0
  name              = "/aws/lambda/${local.name}-canary-abort"
  retention_in_days = 30
}

resource "aws_lambda_function" "canary_abort" {
  count = local.canary_auto ? 1 : 0

  function_name    = "${local.name}-canary-abort"
  role             = aws_iam_role.canary_abort[0].arn
  runtime          = "python3.13"
  handler          = "canary_abort.handler"
  filename         = data.archive_file.canary_abort.output_path
  source_code_hash = data.archive_file.canary_abort.output_base64sha256
  timeout          = 15
  memory_size      = 128

  environment {
    variables = {
      LISTENER_ARN            = aws_lb_listener.https.arn
      STABLE_TARGET_GROUP_ARN = aws_lb_target_group.api_pods.arn
      CANARY_TARGET_GROUP_ARN = aws_lb_target_group.api_canary.arn
      CANARY_PARAMETER_PREFIX = local.canary_param_root
      ALERT_TOPIC_ARN         = aws_sns_topic.alerts.arn
      ENVIRONMENT             = var.environment
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.canary_abort[0].name
  }

  depends_on = [aws_iam_role_policy.canary_abort]
}

# CloudWatch alarms invoke the Lambda directly (no SNS hop, so no delay).
resource "aws_lambda_permission" "canary_abort" {
  for_each = local.canary_auto ? {
    errors    = "${local.name}-canary-errors"
    latency   = "${local.name}-canary-latency"
    unhealthy = "${local.name}-canary-no-healthy-pod"
  } : {}

  statement_id  = "AllowCloudWatchAlarm-${each.key}"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.canary_abort[0].function_name
  principal     = "lambda.alarms.cloudwatch.amazonaws.com"
  source_arn    = "arn:aws:cloudwatch:${var.aws_region}:${data.aws_caller_identity.current.account_id}:alarm:${each.value}"
}
