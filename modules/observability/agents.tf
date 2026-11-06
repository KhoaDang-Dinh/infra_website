# --- Agentic AI: the diagram assistant's agent turns and the public MCP server ----
# The API's log contract: Axoview docs/ai/observability.md. Two JSON lines, both
# counts and a closed vocabulary only (no prompt, page, edit or query):
#   {"event":"ai.agent","outcome":"suggested|malformed|none","suggestions":2,"dropped":0,...}
#     one per agent turn: a chat message sent with a diagram page, where the
#     model may propose edits for the user's checklist.
#   {"event":"mcp.request","method":"tools/call","result":"ok|rejected|error",
#    "outcome":"hit|empty|invalid",...}
#     one per request to the public MCP endpoint (/api/mcp), errors included.
# Filters match words inside the container log record, as logging.tf does; the
# vocabulary is chosen so each word means one thing ("error" in an mcp.request
# line is a failed request only). Same namespace as the chat metrics.
locals {
  agent_metric_filters = var.ai_enabled ? {
    agent_turns     = "\"ai.agent\""
    agent_suggested = "\"ai.agent\" \"suggested\""
    agent_malformed = "\"ai.agent\" \"malformed\""
  } : {}

  mcp_metric_filters = var.docs_search_enabled ? {
    mcp_tool_calls = "\"mcp.request\" \"tools/call\""
    mcp_empty      = "\"mcp.request\" \"empty\""
    mcp_rejected   = "\"mcp.request\" \"rejected\""
    mcp_errors     = "\"mcp.request\" \"error\""
  } : {}
}

resource "aws_cloudwatch_log_metric_filter" "agent" {
  for_each = merge(local.agent_metric_filters, local.mcp_metric_filters)

  name           = "${var.name}-${replace(each.key, "_", "-")}"
  log_group_name = var.application_log_group_name
  pattern        = each.value

  metric_transformation {
    namespace     = local.ai_metric_namespace
    name          = each.key
    value         = "1"
    default_value = "0"
    unit          = "Count"
  }
}

# The agent's quality: the share of turns whose proposed edits all failed the
# operation contract. A model, prompt or contract change that breaks the format
# shows here long before users report an empty checklist. Needs 5 turns in the
# hour to judge, so one odd reply on a quiet day stays quiet.
resource "aws_cloudwatch_metric_alarm" "agent_malformed" {
  count = var.ai_enabled ? 1 : 0

  alarm_name          = "${var.name}-ai-agent-malformed"
  alarm_description   = "Over 25% of the diagram assistant's agent turns in the last hour proposed edits that all failed the operation contract (ai.agent outcome=malformed), with at least 5 turns. Users see advice but an empty checklist. Usually a model or prompt change: compare the model ID and the suggestions contract (Axoview packages/axoview-backend/src/ai/suggestions.js). ${local.where_to_look}"
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0.25
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "share"
    expression  = "IF(turns >= 5, malformed / turns, 0)"
    label       = "Malformed share of agent turns"
    return_data = true
  }
  metric_query {
    id = "turns"
    metric {
      namespace   = local.ai_metric_namespace
      metric_name = "agent_turns"
      period      = 3600
      stat        = "Sum"
    }
  }
  metric_query {
    id = "malformed"
    metric {
      namespace   = local.ai_metric_namespace
      metric_name = "agent_malformed"
      period      = 3600
      stat        = "Sum"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "mcp_errors" {
  count = var.docs_search_enabled ? 1 : 0

  alarm_name        = "${var.name}-mcp-errors"
  alarm_description = "The public MCP endpoint (/api/mcp) failed 5 or more requests (5xx) in each of 2 of the last 3 five-minute periods: AI clients get 'Internal error'. Client mistakes (4xx) do not count. Look for '[mcp] request failed' in the API logs; vector search failures fall back to keyword and do not fail requests. ${local.where_to_look}"
  namespace         = local.ai_metric_namespace
  metric_name       = "mcp_errors"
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

# The endpoint is public and every search can cost one Bedrock embedding until
# the pod's daily budget (AI_MCP_DAILY_VECTOR_LIMIT) runs out. A surge is an
# agent in a loop or abuse: worth knowing even though the budget caps the cost.
resource "aws_cloudwatch_metric_alarm" "mcp_surge" {
  count = var.docs_search_enabled ? 1 : 0

  alarm_name        = "${var.name}-mcp-surge"
  alarm_description = "More than ${var.mcp_tool_calls_alarm_threshold} MCP tool calls in 5 minutes, twice in a row: an AI agent stuck in a loop or abuse of the public endpoint. Cost is capped per pod per day (AI_MCP_DAILY_VECTOR_LIMIT, then keyword-only search), but nothing limits requests per caller: find the callers in the CloudFront traffic logs (this environment's Athena workgroup, uri /api/mcp). ${local.where_to_look}"
  namespace         = local.ai_metric_namespace
  metric_name       = "mcp_tool_calls"
  statistic         = "Sum"
  period            = 300

  evaluation_periods  = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = var.mcp_tool_calls_alarm_threshold
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# --- Dashboard: Agents (placed by logging.tf, below AI chat) ------------------------
locals {
  agents_shown = var.ai_enabled || var.docs_search_enabled
  agents_rows  = local.agents_shown ? 13 : 0

  # Positions are relative to the section; logging.tf places it.
  # for ... if per widget: a conditional would need both branches to have the
  # same type.
  agent_widgets = concat(
    [for w in [{
      type       = "text", x = 0, y = 0, width = 24, height = 1
      properties = { markdown = "## Agents · diagram assistant turns and the public MCP server · alarms: `${var.name}-ai-agent-malformed`, `${var.name}-mcp-*` · counts only, no content" }
    }] : w if local.agents_shown],
    [for w in [{
      type = "metric", x = 0, y = 1, width = 8, height = 6
      properties = {
        title   = "Agent turns by outcome (1 h)", view = "timeSeries", stacked = true
        region  = var.aws_region, period = 3600, stat = "Sum"
        metrics = [for m in ["agent_suggested", "agent_malformed", "agent_turns"] : [local.ai_metric_namespace, m, { label = trimprefix(m, "agent_") }]]
      }
    }] : w if var.ai_enabled],
    [for w in [{
      type = "metric", x = 8, y = 1, width = 8, height = 6
      properties = {
        title   = "MCP tool calls and failures (5 min)", view = "timeSeries", stacked = false
        region  = var.aws_region, period = 300, stat = "Sum"
        metrics = [for m in ["mcp_tool_calls", "mcp_empty", "mcp_rejected", "mcp_errors"] : [local.ai_metric_namespace, m, { label = trimprefix(m, "mcp_") }]]
      }
    }] : w if var.docs_search_enabled],
    # Bedrock publishes these per model ID for the whole account: dev and prod
    # share it, so this panel is not per environment.
    [for w in [{
      type = "metric", x = 16, y = 1, width = 8, height = 6
      properties = {
        title  = "Bedrock, account-wide: invocations, throttles, client errors (5 min)", view = "timeSeries"
        region = var.aws_region, period = 300, stat = "Sum"
        metrics = [
          [{ expression = "SEARCH('{AWS/Bedrock,ModelId} MetricName=\"Invocations\"', 'Sum', 300)", id = "inv", label = "invocations" }],
          [{ expression = "SEARCH('{AWS/Bedrock,ModelId} MetricName=\"InvocationThrottles\"', 'Sum', 300)", id = "thr", label = "throttles" }],
          [{ expression = "SEARCH('{AWS/Bedrock,ModelId} MetricName=\"InvocationClientErrors\"', 'Sum', 300)", id = "cli", label = "client errors" }],
        ]
      }
    }] : w if local.agents_shown],
    [for w in [{
      type = "log", x = 0, y = 7, width = 12, height = 6
      properties = {
        title  = "Agent turns per hour by outcome: suggestions kept and dropped, p95 latency", view = "table"
        region = var.aws_region
        query  = "SOURCE '${var.application_log_group_name}' | filter log like /\"event\":\"ai.agent\"/ | parse log /\"outcome\":\"(?<outcome>[a-z]+)\",\"suggestions\":(?<kept>[0-9]+),\"dropped\":(?<dropped>[0-9]+),\"sources\":(?<sources>[0-9]+),\"latencyMs\":(?<latency>[0-9]+)/ | stats count(*) as turns, sum(kept) as suggestions, sum(dropped) as dropped_edits, pct(latency, 95) as p95_ms by bin(1h), outcome | sort bin(1h) desc | limit 72"
      }
    }] : w if var.ai_enabled],
    [for w in [{
      type = "log", x = 12, y = 7, width = 12, height = 6
      properties = {
        title  = "MCP tool calls (24 h) by tool, outcome and search mode (keyword = vector budget spent or vectors down)", view = "table"
        region = var.aws_region
        query  = "SOURCE '${var.application_log_group_name}' | filter log like /\"event\":\"mcp.request\"/ and log like /\"tools\\/call\"/ | parse log /\"tool\":\"(?<tool>[a-z_]+)\",\"outcome\":\"(?<outcome>[a-z]+)\",\"results\":(?<results>-?[0-9]+),\"mode\":\"(?<mode>[a-z]+)\".*\"latencyMs\":(?<latency>[0-9]+)/ | stats count(*) as calls, pct(latency, 95) as p95_ms by tool, outcome, mode | sort calls desc"
      }
    }] : w if var.docs_search_enabled],
  )
}
