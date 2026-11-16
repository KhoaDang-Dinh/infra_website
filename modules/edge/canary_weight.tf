# API canary that follows the latest release (var.canary_follow_latest; prod).
# docs/breaking-changes.md, "Canary that follows the latest release".
# The alarms and Lambda that abort it: modules/observability/canary_guard.tf.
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
