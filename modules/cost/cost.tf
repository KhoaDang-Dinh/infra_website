# --- Cost control: AWS Budgets and Cost Anomaly Detection -------------------------
# Dev and prod share one AWS account and cost is billed per account, so these
# are account-wide and created in one environment only (cost_controls_enabled,
# on for prod: dev is destroyed and rebuilt, prod stays). Notifications go to
# var.alert_email (GitHub variable ALERT_EMAIL); without it nothing is created.
#
# Request quotas in the API bound how many AI calls are made, not what they
# cost; the Bedrock budget is the money limit's early warning.

locals {
  cost_controls = var.cost_controls_enabled && var.alert_email != ""
}

resource "aws_budgets_budget" "account" {
  count = local.cost_controls ? 1 : 0

  name         = "${var.project_name}-account-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alert_email]
  }
}

resource "aws_budgets_budget" "bedrock" {
  count = local.cost_controls ? 1 : 0

  name         = "${var.project_name}-bedrock-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.bedrock_monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "Service"
    values = ["Amazon Bedrock"]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 50
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }
}

# Unusual spend per AWS service (a runaway Bedrock loop, a NAT data spike),
# compared with each service's own history. Free.
resource "aws_ce_anomaly_monitor" "services" {
  count = local.cost_controls && var.cost_anomaly_monitor_arn == "" ? 1 : 0

  name              = "${var.project_name}-services"
  monitor_type      = "DIMENSIONAL"
  monitor_dimension = "SERVICE"
}

resource "aws_ce_anomaly_subscription" "daily" {
  count = local.cost_controls ? 1 : 0

  name      = "${var.project_name}-cost-anomalies"
  frequency = "DAILY"
  monitor_arn_list = [
    var.cost_anomaly_monitor_arn != "" ? var.cost_anomaly_monitor_arn : aws_ce_anomaly_monitor.services[0].arn
  ]

  subscriber {
    type    = "EMAIL"
    address = var.alert_email
  }

  # Report anomalies with at least $10 of unexpected cost.
  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = ["10"]
    }
  }
}
