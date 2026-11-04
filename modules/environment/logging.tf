# --- Container Insights log groups: retention and metric filters ----------------
# The amazon-cloudwatch-observability add-on (eks.tf) writes to these groups and
# used to create them itself, with no retention, so logs were kept (and billed)
# forever. Terraform now owns them: a new environment creates them before the
# add-on, and an existing one adopts them (.github/scripts/pre-apply-migrations.sh).
# skip_destroy keeps them, and their logs, when an environment is destroyed;
# the next apply adopts them again.

locals {
  container_insights_log_groups = {
    application = var.application_log_retention_days # API, Argo CD, jobs: what you debug with
    dataplane   = var.platform_log_retention_days    # kubelet, kube-proxy, container runtime
    host        = var.platform_log_retention_days    # node system logs
    performance = var.platform_log_retention_days    # metric events; the metrics themselves outlive this
  }
}

resource "aws_cloudwatch_log_group" "container_insights" {
  for_each = local.container_insights_log_groups

  name              = "/aws/containerinsights/${aws_eks_cluster.this.name}/${each.key}"
  retention_in_days = each.value
  skip_destroy      = true
}

# --- AI request metrics (Axoview phase 2) -----------------------------------------
# One namespace per environment (Axoview/AI/<env>): a metric filter with a default
# value cannot also carry dimensions, and dev and prod share the account.
# The API logs one redacted line per AI request (src/ai/observability.js), e.g.
#   {"event":"ai.request","stage":"model","result":"error","latencyMs":812,...}
# inside the container log record. Filters count it by result; the values never
# include prompts, answers or user IDs. Created only with ai_nova_enabled.
locals {
  ai_metric_namespace = "Axoview/AI/${var.environment}"
  ai_metric_filters = local.ai_enabled ? {
    requests = "\"ai.request\""
    errors   = "\"ai.request\" \"error\""    # result=error (no stage name contains "error")
    blocked  = "\"ai.request\" \"blocked\""  # guardrail or tripwire intervened
    rejected = "\"ai.request\" \"rejected\"" # quota or invalid input
  } : {}
}

# Public docs search (docs_search.tf): the docs-index Job's result and the
# public MCP endpoint's traffic (Axoview src/cli/index-manual.js, src/ai/mcp.js;
# neither logs query text).
locals {
  docs_metric_filters = local.docs_search_enabled ? {
    docs_index_failed = "\"axoview_docs_index\" \"result=failed\""
    docs_index_ok     = "\"axoview_docs_index\" \"result=ok\""
    mcp_requests      = "\"mcp.request\""
  } : {}
}

resource "aws_cloudwatch_log_metric_filter" "docs" {
  for_each = local.docs_metric_filters

  name           = "${local.name}-${replace(each.key, "_", "-")}"
  log_group_name = aws_cloudwatch_log_group.container_insights["application"].name
  pattern        = each.value

  metric_transformation {
    namespace     = local.ai_metric_namespace
    name          = each.key
    value         = "1"
    default_value = "0"
    unit          = "Count"
  }
}

resource "aws_cloudwatch_log_metric_filter" "ai" {
  for_each = local.ai_metric_filters

  name           = "${local.name}-ai-${each.key}"
  log_group_name = aws_cloudwatch_log_group.container_insights["application"].name
  pattern        = each.value

  metric_transformation {
    namespace     = local.ai_metric_namespace
    name          = each.key
    value         = "1"
    default_value = "0"
    unit          = "Count"
  }
}

# --- Dashboard: AI and synthetic checks (appended below the existing widgets) -----
locals {
  # for ... if: a conditional would need both branches to have the same type.
  ai_widgets = [for widget in [
    {
      type       = "text", x = 0, y = 74, width = 24, height = 1
      properties = { markdown = "## AI chat · alarms: `${local.name}-ai-*` · no prompts or answers are logged" }
    },
    {
      type = "metric", x = 0, y = 75, width = 12, height = 6
      properties = {
        title   = "AI requests by result (5 min)", view = "timeSeries", stacked = true
        region  = var.aws_region, period = 300, stat = "Sum"
        metrics = [for m in ["requests", "errors", "blocked", "rejected"] : [local.ai_metric_namespace, m, { label = m }]]
      }
    },
    {
      type = "log", x = 12, y = 75, width = 12, height = 6
      properties = {
        title  = "AI per hour: requests, p95 latency, tokens", view = "table"
        region = var.aws_region
        query  = "SOURCE '${aws_cloudwatch_log_group.container_insights["application"].name}' | filter log like /\"event\":\"ai.request\"/ | parse log /\"result\":\"(?<result>[a-z]+)\".*\"latencyMs\":(?<latency>[0-9]+),\"inputTokens\":(?<tokensIn>[0-9]+),\"outputTokens\":(?<tokensOut>[0-9]+)/ | stats count(*) as requests, pct(latency, 95) as p95_ms, sum(tokensIn) as input_tokens, sum(tokensOut) as output_tokens by bin(1h) | sort bin(1h) desc | limit 48"
      }
    },
  ] : widget if local.ai_enabled]

  synthetic_widgets = [for widget in [
    {
      type = "metric", x = 0, y = local.ai_enabled ? 81 : 74, width = 24, height = 4
      properties = {
        title   = "Site from outside (Route 53 health checks, 1 = healthy): app shell and /api/config"
        view    = "timeSeries", region = "us-east-1", period = 60, stat = "Minimum"
        yAxis   = { left = { min = 0, max = 1 } }
        metrics = [for k, check in aws_route53_health_check.site : ["AWS/Route53", "HealthCheckStatus", "HealthCheckId", check.id, { label = k }]]
      }
    },
  ] : widget if length(local.synthetic_checks) > 0]

  operations_widgets = concat(local.ai_widgets, local.synthetic_widgets)
}
