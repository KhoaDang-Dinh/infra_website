# Existing Container Insights log groups are created by the EKS CloudWatch
# add-on and survive cluster teardown (skip_destroy). A fresh Terraform state
# must adopt them rather than attempt CreateLogGroup again.
#
# The Apply infrastructure workflow discovers *exact* existing group names in
# AWS before the plan and sets TF_VAR_existing_container_insights_log_groups.
# Declarative imports run during the normal plan/apply graph, avoiding the
# "Invalid for_each argument" that terraform import CLI hit during early boot.
#
# An empty set means a fresh environment: Terraform creates the groups itself
# before the CloudWatch add-on (modules/cluster/eks.tf depends_on).
variable "existing_container_insights_log_groups" {
  description = "Existing CloudWatch Container Insights groups discovered by CI to import during plan/apply. Never edit manually."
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
  id       = "/aws/containerinsights/axoview-dev/${each.value}"
}
