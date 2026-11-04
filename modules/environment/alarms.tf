# CloudWatch alarms for the events that take /api down or degrade it, with an
# AZ failure first among them (docs/observability.md). Each alarm emails
# var.alert_email through SNS when it fires and again when it recovers.
#
# Missing data: alarms on traffic (5xx, latency) treat no data as fine, since
# a quiet hour has no requests. Health alarms read metrics AWS publishes every
# minute regardless of traffic.

resource "aws_sns_topic" "alerts" {
  name = "${local.name}-alerts"
}

resource "aws_sns_topic_subscription" "alerts_email" {
  count = var.alert_email != "" ? 1 : 0

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

locals {
  alarm_actions = [aws_sns_topic.alerts.arn]
  api_tg_dimensions = {
    LoadBalancer = aws_lb.api.arn_suffix
    TargetGroup  = aws_lb_target_group.api_pods.arn_suffix
  }
}

# --- API availability ---------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "api_down" {
  alarm_name        = "${local.name}-api-down"
  alarm_description = "No API pod is healthy in the ALB: /api fails for every viewer. Check the dashboard's ALB and pod widgets and the axoview namespace."
  namespace         = "AWS/ApplicationELB"
  metric_name       = "HealthyHostCount"
  dimensions        = local.api_tg_dimensions
  statistic         = "Minimum"
  period            = 60

  evaluation_periods  = 2
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "api_degraded" {
  alarm_name        = "${local.name}-api-degraded"
  alarm_description = "Fewer than 2 healthy API pods for 3 minutes: one more failure takes /api down. Typical causes: an AZ or node failure, pods crashing, a stuck rollout."
  namespace         = "AWS/ApplicationELB"
  metric_name       = "HealthyHostCount"
  dimensions        = local.api_tg_dimensions
  statistic         = "Minimum"
  period            = 60

  evaluation_periods  = 3
  comparison_operator = "LessThanThreshold"
  threshold           = 2
  treat_missing_data  = "missing"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# One per AZ: the signature of an AZ failure (or of pods no longer spread).
resource "aws_cloudwatch_metric_alarm" "api_zone" {
  for_each = toset(local.azs)

  alarm_name        = "${local.name}-api-no-healthy-pod-${each.key}"
  alarm_description = "No healthy API pod in ${each.key} for 3 minutes: that AZ may be failing, or the pods are no longer spread over the AZs. /api still works from the other AZ."
  namespace         = "AWS/ApplicationELB"
  metric_name       = "HealthyHostCount"
  dimensions        = merge(local.api_tg_dimensions, { AvailabilityZone = each.key })
  statistic         = "Minimum"
  period            = 60

  evaluation_periods  = 3
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "missing"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "api_5xx_rate" {
  alarm_name          = "${local.name}-api-5xx-rate"
  alarm_description   = "More than 5% of /api requests fail with 5xx (from the pods or the ALB itself) in 3 of 5 minutes, counted only in minutes with at least 10 requests."
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 5
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "rate"
    expression  = "IF(requests >= 10, 100 * (FILL(target5xx, 0) + FILL(alb5xx, 0)) / requests, 0)"
    label       = "5xx % of requests"
    return_data = true
  }

  metric_query {
    id = "requests"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "RequestCount"
      dimensions  = { LoadBalancer = aws_lb.api.arn_suffix }
      stat        = "Sum"
      period      = 60
    }
  }

  metric_query {
    id = "target5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_Target_5XX_Count"
      dimensions  = { LoadBalancer = aws_lb.api.arn_suffix }
      stat        = "Sum"
      period      = 60
    }
  }

  metric_query {
    id = "alb5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_ELB_5XX_Count"
      dimensions  = { LoadBalancer = aws_lb.api.arn_suffix }
      stat        = "Sum"
      period      = 60
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "api_latency" {
  alarm_name         = "${local.name}-api-latency"
  alarm_description  = "p95 /api response time above 2 seconds for 5 minutes."
  namespace          = "AWS/ApplicationELB"
  metric_name        = "TargetResponseTime"
  dimensions         = local.api_tg_dimensions
  extended_statistic = "p95"
  period             = 60

  evaluation_periods  = 5
  comparison_operator = "GreaterThanThreshold"
  threshold           = 2
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# --- Cluster capacity ------------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "nodes_below_minimum" {
  alarm_name        = "${local.name}-nodes-below-minimum"
  alarm_description = "Fewer than ${var.node_min_size} Ready nodes for 5 minutes (node group minimum): an AZ or node failure the node group has not replaced yet, or a Spot reclaim."
  namespace         = "ContainerInsights"
  metric_name       = "cluster_node_count"
  dimensions        = { ClusterName = aws_eks_cluster.this.name }
  statistic         = "Minimum"
  period            = 60

  evaluation_periods  = 5
  comparison_operator = "LessThanThreshold"
  threshold           = var.node_min_size
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "nodes_failed" {
  alarm_name        = "${local.name}-nodes-failed"
  alarm_description = "At least one node has been failing (NotReady) for 5 minutes."
  namespace         = "ContainerInsights"
  metric_name       = "cluster_failed_node_count"
  dimensions        = { ClusterName = aws_eks_cluster.this.name }
  statistic         = "Maximum"
  period            = 60

  evaluation_periods  = 5
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# --- Outbound access (NAT) ------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "nat_errors" {
  count = local.nat_count

  alarm_name          = "${local.name}-nat-${count.index + 1}-errors"
  alarm_description   = "NAT gateway ${count.index + 1} (${local.azs[count.index]}) failed to allocate ports or dropped packets: pods there lose outbound access (Cognito sign-in, ECR pulls, AWS APIs, logs)."
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "problems"
    expression  = "FILL(ports, 0) + IF(FILL(drops, 0) > 100, 1, 0)"
    label       = "port allocation errors, or more than 100 dropped packets a minute"
    return_data = true
  }

  metric_query {
    id = "ports"
    metric {
      namespace   = "AWS/NATGateway"
      metric_name = "ErrorPortAllocation"
      dimensions  = { NatGatewayId = aws_nat_gateway.this[count.index].id }
      stat        = "Sum"
      period      = 60
    }
  }

  metric_query {
    id = "drops"
    metric {
      namespace   = "AWS/NATGateway"
      metric_name = "PacketsDropCount"
      dimensions  = { NatGatewayId = aws_nat_gateway.this[count.index].id }
      stat        = "Sum"
      period      = 60
    }
  }
}

# --- Container health (Container Insights, enhanced observability) ---------------
# The amazon-cloudwatch-observability add-on publishes per-workload container
# states. A deployment that cannot start its containers shows up here within
# minutes, by cause, instead of only as an old site or a failed sync.
locals {
  api_pod_dimensions = {
    ClusterName = aws_eks_cluster.this.name
    Namespace   = "axoview"
    PodName     = "axoview-api"
  }
  where_to_look = "Dashboard ${aws_eks_cluster.this.name}-observability, section Container health; logs: /aws/containerinsights/${aws_eks_cluster.this.name}/application."

  api_container_alarms = {
    crash-looping = {
      metric  = "pod_container_status_waiting_reason_crash_loop_back_off"
      minutes = 3
      what    = "API containers are in CrashLoopBackOff: they start and exit again (bad config, a crash on boot, a missing dependency)."
    }
    image-pull-failing = {
      metric  = "pod_container_status_waiting_reason_image_pull_error"
      minutes = 5
      what    = "API pods cannot pull their image (ErrImagePull / ImagePullBackOff): wrong tag, a placeholder image, or no ECR access."
    }
    config-error = {
      metric  = "pod_container_status_waiting_reason_create_container_config_error"
      minutes = 3
      what    = "API containers cannot be created from their config (CreateContainerConfigError): a missing ConfigMap, Secret or key."
    }
    oom-killed = {
      metric  = "pod_container_status_terminated_reason_oom_killed"
      minutes = 1
      what    = "An API container was killed for running out of memory (OOMKilled): its memory limit is too low for the load."
    }
  }

  # Argo CD PostSync hooks: the frontend only reaches S3 after both succeed.
  deploy_hook_alarms = {
    smoke-test-failed       = { job = "axoview-api-smoke-test", what = "The in-cluster API smoke test failed after a sync, so the new release was not published (the site keeps the old frontend)." }
    frontend-publish-failed = { job = "axoview-frontend-publish", what = "Publishing the frontend to S3 / invalidating CloudFront failed after a sync (the site keeps the old frontend)." }
  }
}

resource "aws_cloudwatch_metric_alarm" "api_containers" {
  for_each = local.api_container_alarms

  alarm_name        = "${local.name}-api-${each.key}"
  alarm_description = "${each.value.what} ${local.where_to_look}"
  namespace         = "ContainerInsights"
  metric_name       = each.value.metric
  dimensions        = local.api_pod_dimensions
  statistic         = "Maximum"
  period            = 60

  evaluation_periods  = each.value.minutes
  datapoints_to_alarm = each.value.minutes
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "deploy_hooks" {
  for_each = local.deploy_hook_alarms

  alarm_name        = "${local.name}-deploy-${each.key}"
  alarm_description = "${each.value.what} The failed Job stays until the next sync, so this clears when a sync succeeds. ${local.where_to_look}"
  namespace         = "ContainerInsights"
  metric_name       = "pod_status_failed"
  dimensions = {
    ClusterName = aws_eks_cluster.this.name
    Namespace   = "axoview"
    PodName     = each.value.job
  }
  statistic = "Maximum"
  period    = 60

  evaluation_periods  = 2
  datapoints_to_alarm = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# --- AI chat (ai_nova_enabled; metrics from logging.tf) ---------------------------
resource "aws_cloudwatch_metric_alarm" "ai_errors" {
  count = local.ai_enabled ? 1 : 0

  alarm_name        = "${local.name}-ai-errors"
  alarm_description = "AI chat requests are failing (Bedrock, the guardrail or storage): 5 or more errors in each of 2 of the last 3 five-minute periods. Users get 'AI service temporarily unavailable'. Look for '[ai] request failed' and AccessDenied/Throttling in the API logs. ${local.where_to_look}"
  namespace         = local.ai_metric_namespace
  metric_name       = "errors"
  statistic         = "Sum"
  period            = 300

  evaluation_periods  = 3
  datapoints_to_alarm = 2
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 5
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "docs_index_failed" {
  count = local.docs_search_enabled ? 1 : 0

  alarm_name        = "${local.name}-docs-index-failed"
  alarm_description = "The docs-index Job could not update the manual's vector index after a release, so the assistant and MCP search fall back to keyword-only search (still working). Its log line 'axoview_docs_index result=failed reason=...' says why; AccessDeniedException on the first run usually means Cohere Embed model access is not enabled in Bedrock for this account and region. ${local.where_to_look}"
  namespace         = local.ai_metric_namespace
  metric_name       = "docs_index_failed"
  statistic         = "Sum"
  period            = 3600

  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "ai_blocked_spike" {
  count = local.ai_enabled ? 1 : 0

  alarm_name        = "${local.name}-ai-blocked-spike"
  alarm_description = "20 or more AI requests blocked by the guardrail or the injection tripwire in 15 minutes: a prompt-injection or abuse attempt, or a guardrail change that is too strict. Telemetry has no content; check quotas and the guardrail version. ${local.where_to_look}"
  namespace         = local.ai_metric_namespace
  metric_name       = "blocked"
  statistic         = "Sum"
  period            = 900

  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 20
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}
