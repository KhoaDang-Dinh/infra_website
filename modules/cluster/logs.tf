# --- Container Insights log groups: retention -----------------------------------
# The amazon-cloudwatch-observability add-on (eks.tf) writes to these groups and
# used to create them itself, with no retention, so logs were kept (and billed)
# forever. Terraform now owns them: a new environment creates them before the
# add-on, and an existing one adopts them (.github/scripts/terraform/discover-existing-log-groups.sh).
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
