# Each environment owns its own dashboard. The
# cluster-specific name keeps dev and prod views separate even in one account.
locals {
  application_log_group = "/aws/containerinsights/${var.cluster_name}/application"

  # Container Insights (enhanced observability) per-workload dimensions of the
  # API Deployment, and the container states that mean a failing deployment
  # (the same ones alarms.tf alarms on).
  api_pod_metric_dims = ["ClusterName", var.cluster_name, "Namespace", "axoview", "PodName", "axoview-api"]
  api_container_problem_metrics = [
    { metric = "pod_container_status_waiting_reason_crash_loop_back_off", label = "CrashLoopBackOff" },
    { metric = "pod_container_status_waiting_reason_image_pull_error", label = "image pull error" },
    { metric = "pod_container_status_waiting_reason_create_container_config_error", label = "config error" },
    { metric = "pod_container_status_waiting_reason_start_error", label = "start error" },
    { metric = "pod_container_status_terminated_reason_oom_killed", label = "OOMKilled" },
  ]

  # Parses the release reporter's line (deploy/k8s/base/release-report.py):
  # axoview_release change=<c> api=<tag> frontend=<tag> commit=<sha> revision=<n> previous_api=<tag> ready=<a>/<d> at=<time> pr=<n> [reason=<r>] title=<text>
  # at=, pr= and title= are parsed apart: lines from before the reporter wrote
  # them still show, with those columns empty. local_time is at= with a space
  # for the T: the time in var.display_utc_offset (log tables show only UTC).
  release_parse = join(" | ", [
    "filter @message like /axoview_release change=/",
    "parse @message /change=(?<change>[a-z]+) api=(?<api>\\S+) frontend=(?<frontend>\\S+) commit=(?<commit>\\S+) revision=(?<revision>[0-9]+) previous_api=(?<previous_api>\\S+) ready=(?<ready>[0-9]+\\/[0-9]+)/",
    "parse log / at=(?<at>\\S+) pr=(?<pr>[0-9-]+)/",
    "parse log / title=(?<title>.+)/",
    "fields replace(at, \"T\", \" \") as local_time",
  ])

  # Metric graphs take the zone as +HHMM.
  metric_timezone = replace(var.display_utc_offset, ":", "")
}

resource "aws_cloudwatch_dashboard" "observability" {
  dashboard_name = "${var.cluster_name}-observability"

  dashboard_body = jsonencode({
    # Every graph in var.display_utc_offset, showing the latest (still filling)
    # data point; set here once rather than on each metric widget. Two for ... if
    # lists, not a conditional (its branches would need the same type); x and y
    # place the widgets, so their order in the list does not matter.
    widgets = concat(
      [
        for widget in local.dashboard_widgets :
        merge(widget, { properties = merge(widget.properties, { timezone = local.metric_timezone, liveData = true }) })
        if widget.type == "metric"
      ],
      [for widget in local.dashboard_widgets : widget if widget.type != "metric"],
    )

    # Log widgets search only the dashboard's time range; the release reporter
    # logs at least every 6 hours (heartbeat), so 7 days always has data.
    start = "-P7D"
  })
}

# The dashboard's widgets, top to bottom (aws_cloudwatch_dashboard above adds
# the time zone and live data to the graphs).
locals {
  dashboard_widgets = concat([
    {
      type = "text", x = 0, y = 0, width = 24, height = 2
      properties = {
        markdown = "## Releases\nOne row per Argo CD sync of the API (deploy/k8s/base/release-report.yaml): **rollout** (new version), **rollback** (back to a version it ran before), **restart** (same version, new pods), **failed** (sync failed; the version it tried), **unchanged**. **pr** and **title**: the pull request the image was built from (open `https://github.com/KhoaDang-Dinh/axoview/pull/<pr>`). Images are ECR tags `<branch>-<commit>`. **local_time** and the graphs are in UTC${var.display_utc_offset}. For live updates, turn on auto-refresh (the ↻ menu, top right)."
      }
    },
    {
      type = "log", x = 0, y = 2, width = 18, height = 3
      properties = {
        title  = "Running now", view = "table"
        region = var.aws_region
        query  = "SOURCE '${local.application_log_group}' | ${local.release_parse} | filter change != \"failed\" | sort @timestamp desc | limit 1 | display local_time, pr, title, api, ready"
      }
    },
    {
      type = "metric", x = 18, y = 2, width = 6, height = 3
      properties = {
        title   = "API pods now", view = "singleValue"
        region  = var.aws_region, period = 60, stat = "Maximum"
        metrics = [["ContainerInsights", "service_number_of_running_pods", "ClusterName", var.cluster_name, "Namespace", "axoview", "Service", "axoview-api", { label = "running API pods" }]]
      }
    },
    {
      type = "log", x = 0, y = 5, width = 24, height = 7
      properties = {
        title  = "Release history (rollouts, rollbacks, restarts, failed syncs)", view = "table"
        region = var.aws_region
        query  = "SOURCE '${local.application_log_group}' | ${local.release_parse} | filter change != \"current\" | sort @timestamp desc | limit 50 | display local_time, change, pr, title, api, previous_api, ready"
      }
    },
    {
      type = "text", x = 0, y = 12, width = 24, height = 1
      properties = {
        markdown = "## Container health · alarms: `${var.name}-api-*`, `${var.name}-deploy-*` (modules/observability/alarms.tf)"
      }
    },
    {
      type = "metric", x = 0, y = 13, width = 14, height = 3
      properties = {
        title   = "API containers in a problem state now (should all be 0)", view = "singleValue"
        region  = var.aws_region, period = 60, stat = "Maximum"
        metrics = [for m in local.api_container_problem_metrics : concat(["ContainerInsights", m.metric], local.api_pod_metric_dims, [{ label = m.label }])]
      }
    },
    {
      type = "metric", x = 14, y = 13, width = 10, height = 3
      properties = {
        title  = "API pods: ready, pending, failed, restarts (5 min)", view = "singleValue"
        region = var.aws_region, period = 300, stat = "Maximum"
        metrics = [
          concat(["ContainerInsights", "pod_status_ready"], local.api_pod_metric_dims, [{ label = "ready" }]),
          concat(["ContainerInsights", "pod_status_pending"], local.api_pod_metric_dims, [{ label = "pending" }]),
          concat(["ContainerInsights", "pod_status_failed"], local.api_pod_metric_dims, [{ label = "failed" }]),
          concat(["ContainerInsights", "pod_number_of_container_restarts"], local.api_pod_metric_dims, [{ label = "restarts" }]),
        ]
      }
    },
    {
      type = "metric", x = 0, y = 16, width = 12, height = 6
      properties = {
        title  = "API container problems over time (any line above 0 is a failing deployment)", view = "timeSeries"
        region = var.aws_region, period = 60, stat = "Maximum"
        metrics = concat(
          [for m in local.api_container_problem_metrics : concat(["ContainerInsights", m.metric], local.api_pod_metric_dims, [{ label = m.label }])],
          [concat(["ContainerInsights", "pod_number_of_container_restarts"], local.api_pod_metric_dims, [{ label = "restarts" }])],
        )
        yAxis = { left = { min = 0 } }
      }
    },
    {
      # release-report.py writes reason=<r>[,<r>...] on failed syncs; lines
      # from before that have an empty reason.
      type = "log", x = 12, y = 16, width = 12, height = 6
      properties = {
        title  = "Failed syncs and why (api_image_not_set, api_pods:<reason>, smoke_test_failed, frontend_publish_failed)", view = "table"
        region = var.aws_region
        query  = "SOURCE '${local.application_log_group}' | ${local.release_parse} | filter change = \"failed\" | parse log / reason=(?<reason>\\S+)/ | sort @timestamp desc | limit 20 | display local_time, pr, title, api, ready, reason"
      }
    },
    {
      type = "log", x = 0, y = 22, width = 12, height = 6
      properties = {
        title  = "Deployment steps: smoke test, frontend publish, release report (newest first)", view = "table"
        region = var.aws_region
        query  = "SOURCE '${local.application_log_group}' | filter kubernetes.namespace_name = \"axoview\" and kubernetes.pod_name like /^axoview-(api-smoke-test|frontend-publish|release-)/ | sort @timestamp desc | limit 60 | display @timestamp, kubernetes.pod_name, log"
      }
    },
    {
      type = "log", x = 12, y = 22, width = 12, height = 6
      properties = {
        title  = "Important log lines: errors, failures, warnings in Axoview and Argo CD", view = "table"
        region = var.aws_region
        query  = "SOURCE '${local.application_log_group}' | filter kubernetes.namespace_name in [\"axoview\", \"argocd\"] | filter log like /(?i)(fatal|panic|error|exception|unhandled|failed|denied|refused|timed out|oomkilled|backoff|level=warn)/ | filter log not like /errors=0|axoview_release change=(rollout|rollback|restart|unchanged|current) / | parse log /(?i)(?<level>fatal|panic|error|exception|unhandled|failed|denied|refused|timed out|oomkilled|backoff|warn)/ | sort @timestamp desc | limit 100 | display @timestamp, level, kubernetes.namespace_name, kubernetes.pod_name, log"
      }
    },
    {
      type = "log", x = 0, y = 28, width = 12, height = 6
      properties = {
        title  = "Releases per day", view = "bar", stacked = true
        region = var.aws_region
        query  = "SOURCE '${local.application_log_group}' | ${local.release_parse} | stats sum(strcontains(change, \"rollout\")) as rollouts, sum(strcontains(change, \"rollback\")) as rollbacks, sum(strcontains(change, \"restart\")) as restarts, sum(strcontains(change, \"failed\")) as failed by bin(1d)"
      }
    },
    {
      type = "metric", x = 12, y = 28, width = 12, height = 6
      properties = {
        title   = "API pods running (autoscaling 2-6; a rollout adds one, then replaces the old ones)", view = "timeSeries"
        region  = var.aws_region, period = 60, stat = "Maximum"
        metrics = [["ContainerInsights", "service_number_of_running_pods", "ClusterName", var.cluster_name, "Namespace", "axoview", "Service", "axoview-api", { label = "running API pods" }]]
        yAxis   = { left = { min = 0, max = 7 } }
        annotations = {
          horizontal = [
            { value = 2, label = "minimum" },
            { value = 6, label = "maximum" },
          ]
        }
      }
    },
    {
      type = "metric", x = 0, y = 34, width = 24, height = 6
      properties = {
        title  = "API CPU and memory per pod (prod: % of request, what the autoscaler uses; scale up at 90%, down below 65%)", view = "timeSeries"
        region = var.aws_region, period = 60, stat = "Average"
        metrics = [
          ["ContainerInsights", "pod_cpu_utilization_over_pod_limit", "ClusterName", var.cluster_name, "Namespace", "axoview", "Service", "axoview-api", { label = "CPU" }],
          ["ContainerInsights", "pod_memory_utilization_over_pod_limit", "ClusterName", var.cluster_name, "Namespace", "axoview", "Service", "axoview-api", { label = "memory" }],
        ]
        yAxis = { left = { min = 0, max = 100, label = "%" } }
        annotations = {
          horizontal = [
            { value = 90, label = "scale up", color = "#d62728" },
            { value = 65, label = "scale down (after 5 min)", color = "#2ca02c" },
          ]
        }
      }
    },
    {
      type = "metric", x = 0, y = 40, width = 12, height = 6
      properties = {
        title  = "ALB requests per API pod (least outstanding requests keeps these close), canary requests and 5xx", view = "timeSeries"
        region = var.aws_region, period = 60, stat = "Sum"
        metrics = [
          ["AWS/ApplicationELB", "RequestCountPerTarget", "TargetGroup", var.api_target_group_arn_suffix, { label = "requests per pod" }],
          ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "TargetGroup", var.api_target_group_arn_suffix, "LoadBalancer", var.api_load_balancer_arn_suffix, { label = "5xx from pods" }],
          ["AWS/ApplicationELB", "RequestCount", "TargetGroup", var.api_canary_target_group_arn_suffix, "LoadBalancer", var.api_load_balancer_arn_suffix, { label = "canary requests" }],
          ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "TargetGroup", var.api_canary_target_group_arn_suffix, "LoadBalancer", var.api_load_balancer_arn_suffix, { label = "5xx from canary" }],
        ]
      }
    },
    {
      type = "metric", x = 12, y = 40, width = 12, height = 6
      properties = {
        title  = "ALB healthy API pods and response time", view = "timeSeries"
        region = var.aws_region, period = 60
        metrics = [
          ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", var.api_target_group_arn_suffix, "LoadBalancer", var.api_load_balancer_arn_suffix, { label = "healthy pods", stat = "Minimum" }],
          ["AWS/ApplicationELB", "TargetResponseTime", "TargetGroup", var.api_target_group_arn_suffix, "LoadBalancer", var.api_load_balancer_arn_suffix, { label = "p95 response (s)", stat = "p95", yAxis = "right" }],
          ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", var.api_canary_target_group_arn_suffix, "LoadBalancer", var.api_load_balancer_arn_suffix, { label = "healthy canary pods", stat = "Minimum" }],
          ["AWS/ApplicationELB", "TargetResponseTime", "TargetGroup", var.api_canary_target_group_arn_suffix, "LoadBalancer", var.api_load_balancer_arn_suffix, { label = "canary p95 response (s)", stat = "p95", yAxis = "right" }],
        ]
      }
    },
    {
      type = "metric", x = 0, y = 46, width = 12, height = 6
      properties = {
        title   = "Node CPU utilization", view = "timeSeries"
        region  = var.aws_region, period = 300
        metrics = [["ContainerInsights", "node_cpu_utilization", "ClusterName", var.cluster_name]]
      }
    },
    {
      type = "metric", x = 12, y = 46, width = 12, height = 6
      properties = {
        title   = "Node memory utilization", view = "timeSeries"
        region  = var.aws_region, period = 300
        metrics = [["ContainerInsights", "node_memory_utilization", "ClusterName", var.cluster_name]]
      }
    },
    {
      type = "metric", x = 0, y = 52, width = 12, height = 6
      properties = {
        title  = "Axoview container restarts", view = "timeSeries"
        region = var.aws_region, period = 300
        # Each entry in metrics is an array, even one holding only an
        # expression; a bare object fails PutDashboard ("Should be array").
        metrics = [[{
          expression = "SEARCH('{ContainerInsights,PodName,Namespace,ClusterName} MetricName=\"pod_number_of_container_restarts\" Namespace=\"axoview\" ClusterName=\"${var.cluster_name}\"', 'Maximum', 300)"
          id         = "e1", label = "Axoview restarts"
        }]]
      }
    },
    {
      type = "metric", x = 12, y = 52, width = 12, height = 6
      properties = {
        title  = "Argo CD container restarts", view = "timeSeries"
        region = var.aws_region, period = 300
        # Each entry in metrics is an array, even one holding only an
        # expression; a bare object fails PutDashboard ("Should be array").
        metrics = [[{
          expression = "SEARCH('{ContainerInsights,PodName,Namespace,ClusterName} MetricName=\"pod_number_of_container_restarts\" Namespace=\"argocd\" ClusterName=\"${var.cluster_name}\"', 'Maximum', 300)"
          id         = "e1", label = "Argo CD restarts"
        }]]
      }
    },
    {
      type = "alarm", x = 0, y = 58, width = 12, height = 6
      properties = {
        title = "Alarms (modules/observability/alarms.tf)"
        alarms = concat(
          [
            aws_cloudwatch_metric_alarm.api_down.arn,
            aws_cloudwatch_metric_alarm.api_degraded.arn,
            aws_cloudwatch_metric_alarm.api_5xx_rate.arn,
            aws_cloudwatch_metric_alarm.api_latency.arn,
            aws_cloudwatch_metric_alarm.nodes_below_minimum.arn,
            aws_cloudwatch_metric_alarm.nodes_failed.arn,
          ],
          [for alarm in aws_cloudwatch_metric_alarm.api_zone : alarm.arn],
          aws_cloudwatch_metric_alarm.nat_errors[*].arn,
          aws_cloudwatch_metric_alarm.canary_errors[*].arn,
          aws_cloudwatch_metric_alarm.canary_latency[*].arn,
          aws_cloudwatch_metric_alarm.canary_unhealthy[*].arn,
          aws_cloudwatch_metric_alarm.ai_errors[*].arn,
          aws_cloudwatch_metric_alarm.ai_blocked_spike[*].arn,
          aws_cloudwatch_metric_alarm.docs_index_failed[*].arn,
          [for alarm in aws_cloudwatch_metric_alarm.api_containers : alarm.arn],
          [for alarm in aws_cloudwatch_metric_alarm.deploy_hooks : alarm.arn],
        )
      }
    },
    {
      type = "metric", x = 12, y = 58, width = 12, height = 6
      properties = {
        title  = "Healthy API pods per AZ (one line at 0 = that AZ is down or pods are not spread)", view = "timeSeries"
        region = var.aws_region, period = 60, stat = "Minimum"
        metrics = [
          for az in var.azs :
          ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", var.api_target_group_arn_suffix, "LoadBalancer", var.api_load_balancer_arn_suffix, "AvailabilityZone", az, { label = az }]
        ]
      }
    },
    {
      type = "log", x = 0, y = 64, width = 24, height = 10
      properties = {
        title  = "Axoview and Argo CD container logs", view = "table"
        region = var.aws_region
        query  = "SOURCE '/aws/containerinsights/${var.cluster_name}/application' | filter kubernetes.namespace_name in [\"axoview\", \"argocd\"] | fields @timestamp, kubernetes.namespace_name, kubernetes.pod_name, kubernetes.container_name, log | sort @timestamp desc | limit 100"
      }
    }
  ], local.operations_widgets)
}
