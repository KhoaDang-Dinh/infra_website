# Import Container Insights log groups preserved by CloudWatch / skip_destroy.
# The workflow discovers existing groups from AWS before planning; fresh
# environments pass an empty set and Terraform creates the four groups.
variable "existing_container_insights_log_groups" {
  description = "Existing CloudWatch Container Insights groups discovered by CI for import during plan/apply."
  type        = set(string)
  default     = []

  validation {
    condition = alltrue([
      for group in var.existing_container_insights_log_groups :
      contains(["application", "dataplane", "host", "performance"], group)
    ])
    error_message = "Only application, dataplane, host and performance are valid existing Container Insights groups."
  }
}

import {
  for_each = var.existing_container_insights_log_groups
  to       = module.environment.module.cluster.aws_cloudwatch_log_group.container_insights[each.key]
  id       = "/aws/containerinsights/axoview-prod/${each.value}"
}
