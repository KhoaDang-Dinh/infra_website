# Plans modules/observability with mocked AWS and checks the Agents section
# (agents.tf): metric filters and alarms exist only for the features that are
# on, the filters match the API's log vocabulary (Axoview docs/ai/observability.md),
# and the dashboard places the section between AI chat and the synthetic checks.
# Runs are mocked applies, so the dashboard JSON is known.
# Run from modules/observability: tofu init -backend=false && tofu test

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:ap-southeast-1:123456789012:mock" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
}
mock_provider "aws" {
  alias = "us_east_1"

  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:us-east-1:123456789012:mock" }
  }
}
mock_provider "archive" {}

variables {
  name                               = "axoview-dev"
  environment                        = "dev"
  aws_region                         = "ap-southeast-1"
  domain_name                        = "dev.example.com"
  alert_email                        = ""
  node_min_size                      = 1
  synthetic_checks_enabled           = false
  canary_follow_latest               = false
  canary_param_root                  = "/axoview/dev/canary"
  cluster_name                       = "axoview-dev"
  application_log_group_name         = "/aws/containerinsights/axoview-dev/application"
  azs                                = ["ap-southeast-1a", "ap-southeast-1b"]
  nat_count                          = 1
  nat_gateway_ids                    = ["nat-0123456789abcdef0"]
  api_load_balancer_arn_suffix       = "app/axoview-dev-api/1"
  api_listener_arn                   = "arn:aws:elasticloadbalancing:ap-southeast-1:123456789012:listener/app/axoview-dev-api/1/2"
  api_target_group_arn               = "arn:aws:elasticloadbalancing:ap-southeast-1:123456789012:targetgroup/axoview-dev-api-pods/1"
  api_target_group_arn_suffix        = "targetgroup/axoview-dev-api-pods/1"
  api_canary_target_group_arn        = "arn:aws:elasticloadbalancing:ap-southeast-1:123456789012:targetgroup/axoview-dev-api-canary/2"
  api_canary_target_group_arn_suffix = "targetgroup/axoview-dev-api-canary/2"
  ai_enabled                         = false
  docs_search_enabled                = false
}

run "off_without_ai" {
  command = apply

  assert {
    condition = (
      length(aws_cloudwatch_log_metric_filter.agent) == 0 &&
      length(aws_cloudwatch_metric_alarm.agent_malformed) == 0 &&
      length(aws_cloudwatch_metric_alarm.mcp_errors) == 0 &&
      length(aws_cloudwatch_metric_alarm.mcp_surge) == 0
    )
    error_message = "With AI and docs search off there must be no agent filters or alarms."
  }

  assert {
    condition     = !strcontains(aws_cloudwatch_dashboard.observability.dashboard_body, "## Agents")
    error_message = "With AI and docs search off the dashboard has no Agents section."
  }
}

run "agents_and_mcp_on" {
  command = apply

  variables {
    ai_enabled               = true
    docs_search_enabled      = true
    synthetic_checks_enabled = true
  }

  assert {
    condition = (
      sort(keys(aws_cloudwatch_log_metric_filter.agent)) ==
      sort(["agent_turns", "agent_suggested", "agent_malformed", "mcp_tool_calls", "mcp_empty", "mcp_rejected", "mcp_errors"])
    )
    error_message = "Every agent and MCP outcome needs its metric filter."
  }

  # The words the API writes (Axoview src/ai/observability.js).
  assert {
    condition = (
      aws_cloudwatch_log_metric_filter.agent["agent_malformed"].pattern == "\"ai.agent\" \"malformed\"" &&
      aws_cloudwatch_log_metric_filter.agent["mcp_errors"].pattern == "\"mcp.request\" \"error\"" &&
      aws_cloudwatch_log_metric_filter.agent["mcp_errors"].log_group_name == "/aws/containerinsights/axoview-dev/application" &&
      aws_cloudwatch_log_metric_filter.agent["mcp_errors"].metric_transformation[0].namespace == "Axoview/AI/dev"
    )
    error_message = "Filters must match the API's log vocabulary in the environment's namespace."
  }

  assert {
    condition = (
      length(aws_cloudwatch_metric_alarm.agent_malformed) == 1 &&
      length(aws_cloudwatch_metric_alarm.mcp_errors) == 1 &&
      aws_cloudwatch_metric_alarm.mcp_surge[0].threshold == 1500
    )
    error_message = "The agent quality, MCP failure and MCP surge alarms exist when their features are on."
  }

  assert {
    condition     = one([for q in aws_cloudwatch_metric_alarm.agent_malformed[0].metric_query : q.expression if q.return_data == true]) == "IF(turns >= 5, malformed / turns, 0)"
    error_message = "The malformed alarm judges the share of turns, and only with 5 or more turns."
  }

  # AI chat ends at row 81; Agents takes 13 rows; the synthetic checks follow.
  assert {
    condition = (
      length([for w in jsondecode(aws_cloudwatch_dashboard.observability.dashboard_body).widgets : w
      if w.type == "text" && strcontains(w.properties.markdown, "## Agents") && w.y == 81]) == 1 &&
      length([for w in jsondecode(aws_cloudwatch_dashboard.observability.dashboard_body).widgets : w
      if w.type == "metric" && strcontains(w.properties.title, "Site from outside") && w.y == 94]) == 1
    )
    error_message = "The Agents section sits below AI chat and above the synthetic checks."
  }
}

run "mcp_only" {
  command = apply

  variables {
    docs_search_enabled = true
  }

  assert {
    condition     = sort(keys(aws_cloudwatch_log_metric_filter.agent)) == sort(["mcp_tool_calls", "mcp_empty", "mcp_rejected", "mcp_errors"])
    error_message = "Docs search without the chat: MCP filters only."
  }

  assert {
    condition     = length(aws_cloudwatch_metric_alarm.agent_malformed) == 0 && length(aws_cloudwatch_metric_alarm.mcp_errors) == 1
    error_message = "Docs search without the chat: MCP alarms only."
  }
}
