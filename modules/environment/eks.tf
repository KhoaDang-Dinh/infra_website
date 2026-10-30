resource "aws_iam_role" "eks_cluster" {
  name = "${local.name}-eks-cluster"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_cluster" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_iam_role" "eks_nodes" {
  name = "${local.name}-eks-nodes"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_nodes_worker" {
  role       = aws_iam_role.eks_nodes.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "eks_nodes_ecr" {
  role       = aws_iam_role.eks_nodes.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly"
}

resource "aws_iam_role_policy_attachment" "eks_nodes_cni" {
  role       = aws_iam_role.eks_nodes.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_launch_template" "nodes" {
  name_prefix = "${local.name}-nodes-"

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name = "${local.name}-eks-node"
    }
  }
}

resource "aws_eks_cluster" "this" {
  name     = local.name
  role_arn = aws_iam_role.eks_cluster.arn
  version  = var.kubernetes_version

  access_config {
    authentication_mode = "API"
  }

  vpc_config {
    subnet_ids              = concat(aws_subnet.public[*].id, aws_subnet.private[*].id)
    endpoint_private_access = true
    endpoint_public_access  = true
  }

  depends_on = [aws_iam_role_policy_attachment.eks_cluster]
}

resource "aws_eks_access_entry" "deployment" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = var.deployment_role_arn
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "deployment_admin" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = var.deployment_role_arn
  policy_arn    = "arn:${data.aws_partition.current.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }

  depends_on = [aws_eks_access_entry.deployment]
}

resource "aws_eks_node_group" "this" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${local.name}-general"
  node_role_arn   = aws_iam_role.eks_nodes.arn
  subnet_ids      = aws_subnet.private[*].id
  instance_types  = var.node_instance_types
  capacity_type   = var.node_capacity_type

  scaling_config {
    min_size     = var.node_min_size
    desired_size = var.node_desired_size
    max_size     = var.node_max_size
  }

  update_config {
    max_unavailable = 1
  }

  launch_template {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }

  depends_on = [
    aws_iam_role_policy_attachment.eks_nodes_worker,
    aws_iam_role_policy_attachment.eks_nodes_ecr,
    aws_iam_role_policy_attachment.eks_nodes_cni,
  ]
}

resource "aws_eks_addon" "pod_identity" {
  cluster_name = aws_eks_cluster.this.name
  addon_name   = "eks-pod-identity-agent"

  depends_on = [aws_eks_node_group.this]
}

resource "aws_eks_addon" "metrics_server" {
  cluster_name = aws_eks_cluster.this.name
  addon_name   = "metrics-server"

  depends_on = [aws_eks_node_group.this]
}

resource "aws_iam_role" "cloudwatch_observability" {
  name = "${local.name}-cloudwatch-observability"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cloudwatch_agent" {
  role       = aws_iam_role.cloudwatch_observability.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_iam_role_policy_attachment" "xray_write" {
  role       = aws_iam_role.cloudwatch_observability.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AWSXrayWriteOnlyAccess"
}

resource "aws_eks_addon" "cloudwatch_observability" {
  cluster_name = aws_eks_cluster.this.name
  addon_name   = "amazon-cloudwatch-observability"

  pod_identity_association {
    role_arn        = aws_iam_role.cloudwatch_observability.arn
    service_account = "cloudwatch-agent"
  }

  depends_on = [
    aws_eks_addon.pod_identity,
    aws_iam_role_policy_attachment.cloudwatch_agent,
    aws_iam_role_policy_attachment.xray_write,
  ]
}

# Each environment module instance owns its own dashboard and log group. The
# cluster-specific name keeps dev and prod views separate even in one account.
locals {
  application_log_group = "/aws/containerinsights/${aws_eks_cluster.this.name}/application"

  # Parses the release reporter's line (deploy/k8s/base/release-report.py):
  # axoview_release change=<c> api=<tag> frontend=<tag> commit=<sha> revision=<n> previous_api=<tag> ready=<a>/<d>
  release_parse = "filter @message like /axoview_release change=/ | parse @message /change=(?<change>[a-z]+) api=(?<api>\\S+) frontend=(?<frontend>\\S+) commit=(?<commit>\\S+) revision=(?<revision>[0-9]+) previous_api=(?<previous_api>\\S+) ready=(?<ready>[0-9]+\\/[0-9]+)/"
}

resource "aws_cloudwatch_dashboard" "observability" {
  dashboard_name = "${aws_eks_cluster.this.name}-observability"

  dashboard_body = jsonencode({
    # Log widgets search only the dashboard's time range; the release reporter
    # logs at least every 6 hours (heartbeat), so 7 days always has data.
    start = "-P7D"
    widgets = [
      {
        type = "text", x = 0, y = 0, width = 24, height = 2
        properties = {
          markdown = "## Releases\nOne row per Argo CD sync of the API (deploy/k8s/base/release-report.yaml): **rollout** (new version), **rollback** (back to a version it ran before), **restart** (same version, new pods), **failed** (sync failed; the version it tried), **unchanged**. Versions are image tags `<branch>-<commit>`; open a commit at `https://github.com/KhoaDang-Dinh/axoview/commit/<commit>`."
        }
      },
      {
        type = "log", x = 0, y = 2, width = 18, height = 3
        properties = {
          title  = "Running now", view = "table"
          region = var.aws_region
          query  = "SOURCE '${local.application_log_group}' | ${local.release_parse} | filter change != \"failed\" | sort @timestamp desc | limit 1 | display @timestamp, api, frontend, commit, revision, ready"
        }
      },
      {
        type = "metric", x = 18, y = 2, width = 6, height = 3
        properties = {
          title   = "API pods now", view = "singleValue"
          region  = var.aws_region, period = 60, stat = "Maximum"
          metrics = [["ContainerInsights", "service_number_of_running_pods", "ClusterName", aws_eks_cluster.this.name, "Namespace", "axoview", "Service", "axoview-api", { label = "running API pods" }]]
        }
      },
      {
        type = "log", x = 0, y = 5, width = 24, height = 7
        properties = {
          title  = "Release history (rollouts, rollbacks, restarts, failed syncs)", view = "table"
          region = var.aws_region
          query  = "SOURCE '${local.application_log_group}' | ${local.release_parse} | filter change != \"current\" | sort @timestamp desc | limit 50 | display @timestamp, change, api, previous_api, frontend, commit, revision, ready"
        }
      },
      {
        type = "log", x = 0, y = 12, width = 12, height = 6
        properties = {
          title  = "Releases per day", view = "bar", stacked = true
          region = var.aws_region
          query  = "SOURCE '${local.application_log_group}' | ${local.release_parse} | stats sum(strcontains(change, \"rollout\")) as rollouts, sum(strcontains(change, \"rollback\")) as rollbacks, sum(strcontains(change, \"restart\")) as restarts, sum(strcontains(change, \"failed\")) as failed by bin(1d)"
        }
      },
      {
        type = "metric", x = 12, y = 12, width = 12, height = 6
        properties = {
          title   = "API pods running (autoscaling 2-6; a rollout adds one, then replaces the old ones)", view = "timeSeries"
          region  = var.aws_region, period = 60, stat = "Maximum"
          metrics = [["ContainerInsights", "service_number_of_running_pods", "ClusterName", aws_eks_cluster.this.name, "Namespace", "axoview", "Service", "axoview-api", { label = "running API pods" }]]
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
        type = "metric", x = 0, y = 18, width = 24, height = 6
        properties = {
          title  = "API CPU and memory per pod (prod: % of request, what the autoscaler uses; scale up at 90%, down below 65%)", view = "timeSeries"
          region = var.aws_region, period = 60, stat = "Average"
          metrics = [
            ["ContainerInsights", "pod_cpu_utilization_over_pod_limit", "ClusterName", aws_eks_cluster.this.name, "Namespace", "axoview", "Service", "axoview-api", { label = "CPU" }],
            ["ContainerInsights", "pod_memory_utilization_over_pod_limit", "ClusterName", aws_eks_cluster.this.name, "Namespace", "axoview", "Service", "axoview-api", { label = "memory" }],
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
        type = "metric", x = 0, y = 24, width = 12, height = 6
        properties = {
          title  = "ALB requests per API pod (least outstanding requests keeps these close), canary requests and 5xx", view = "timeSeries"
          region = var.aws_region, period = 60, stat = "Sum"
          metrics = [
            ["AWS/ApplicationELB", "RequestCountPerTarget", "TargetGroup", aws_lb_target_group.api_pods.arn_suffix, { label = "requests per pod" }],
            ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "TargetGroup", aws_lb_target_group.api_pods.arn_suffix, "LoadBalancer", aws_lb.api.arn_suffix, { label = "5xx from pods" }],
            ["AWS/ApplicationELB", "RequestCount", "TargetGroup", aws_lb_target_group.api_canary.arn_suffix, "LoadBalancer", aws_lb.api.arn_suffix, { label = "canary requests" }],
            ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "TargetGroup", aws_lb_target_group.api_canary.arn_suffix, "LoadBalancer", aws_lb.api.arn_suffix, { label = "5xx from canary" }],
          ]
        }
      },
      {
        type = "metric", x = 12, y = 24, width = 12, height = 6
        properties = {
          title  = "ALB healthy API pods and response time", view = "timeSeries"
          region = var.aws_region, period = 60
          metrics = [
            ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", aws_lb_target_group.api_pods.arn_suffix, "LoadBalancer", aws_lb.api.arn_suffix, { label = "healthy pods", stat = "Minimum" }],
            ["AWS/ApplicationELB", "TargetResponseTime", "TargetGroup", aws_lb_target_group.api_pods.arn_suffix, "LoadBalancer", aws_lb.api.arn_suffix, { label = "p95 response (s)", stat = "p95", yAxis = "right" }],
            ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", aws_lb_target_group.api_canary.arn_suffix, "LoadBalancer", aws_lb.api.arn_suffix, { label = "healthy canary pods", stat = "Minimum" }],
            ["AWS/ApplicationELB", "TargetResponseTime", "TargetGroup", aws_lb_target_group.api_canary.arn_suffix, "LoadBalancer", aws_lb.api.arn_suffix, { label = "canary p95 response (s)", stat = "p95", yAxis = "right" }],
          ]
        }
      },
      {
        type = "metric", x = 0, y = 30, width = 12, height = 6
        properties = {
          title   = "Node CPU utilization", view = "timeSeries"
          region  = var.aws_region, period = 300
          metrics = [["ContainerInsights", "node_cpu_utilization", "ClusterName", aws_eks_cluster.this.name]]
        }
      },
      {
        type = "metric", x = 12, y = 30, width = 12, height = 6
        properties = {
          title   = "Node memory utilization", view = "timeSeries"
          region  = var.aws_region, period = 300
          metrics = [["ContainerInsights", "node_memory_utilization", "ClusterName", aws_eks_cluster.this.name]]
        }
      },
      {
        type = "metric", x = 0, y = 36, width = 12, height = 6
        properties = {
          title  = "Axoview container restarts", view = "timeSeries"
          region = var.aws_region, period = 300
          # Each entry in metrics is an array, even one holding only an
          # expression; a bare object fails PutDashboard ("Should be array").
          metrics = [[{
            expression = "SEARCH('{ContainerInsights,PodName,Namespace,ClusterName} MetricName=\"pod_number_of_container_restarts\" Namespace=\"axoview\" ClusterName=\"${aws_eks_cluster.this.name}\"', 'Maximum', 300)"
            id         = "e1", label = "Axoview restarts"
          }]]
        }
      },
      {
        type = "metric", x = 12, y = 36, width = 12, height = 6
        properties = {
          title  = "Argo CD container restarts", view = "timeSeries"
          region = var.aws_region, period = 300
          # Each entry in metrics is an array, even one holding only an
          # expression; a bare object fails PutDashboard ("Should be array").
          metrics = [[{
            expression = "SEARCH('{ContainerInsights,PodName,Namespace,ClusterName} MetricName=\"pod_number_of_container_restarts\" Namespace=\"argocd\" ClusterName=\"${aws_eks_cluster.this.name}\"', 'Maximum', 300)"
            id         = "e1", label = "Argo CD restarts"
          }]]
        }
      },
      {
        type = "alarm", x = 0, y = 42, width = 12, height = 6
        properties = {
          title = "Alarms (modules/environment/alarms.tf)"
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
          )
        }
      },
      {
        type = "metric", x = 12, y = 42, width = 12, height = 6
        properties = {
          title  = "Healthy API pods per AZ (one line at 0 = that AZ is down or pods are not spread)", view = "timeSeries"
          region = var.aws_region, period = 60, stat = "Minimum"
          metrics = [
            for az in local.azs :
            ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", aws_lb_target_group.api_pods.arn_suffix, "LoadBalancer", aws_lb.api.arn_suffix, "AvailabilityZone", az, { label = az }]
          ]
        }
      },
      {
        type = "log", x = 0, y = 48, width = 24, height = 10
        properties = {
          title  = "Axoview and Argo CD container logs", view = "table"
          region = var.aws_region
          query  = "SOURCE '/aws/containerinsights/${aws_eks_cluster.this.name}/application' | fields @timestamp, k8s.namespace.name, k8s.pod.name, k8s.container.name, @message | filter k8s.namespace.name in [\"axoview\", \"argocd\"] | sort @timestamp desc | limit 100"
        }
      },
      {
        # release-report.py appends reason=<r>[,<r>...] to failed syncs; lines
        # from before that have an empty reason.
        type = "log", x = 0, y = 58, width = 24, height = 5
        properties = {
          title  = "Failed syncs and why (api_image_not_set, api_pods:<reason>, smoke_test_failed, frontend_publish_failed)", view = "table"
          region = var.aws_region
          query  = "SOURCE '${local.application_log_group}' | filter @message like /axoview_release change=failed/ | parse @message /api=(?<api>\\S+) .*ready=(?<ready>[0-9]+\\/[0-9]+)(?<rest>[^\"]*)/ | fields replace(rest, \" reason=\", \"\") as reason | sort @timestamp desc | limit 20 | display @timestamp, api, ready, reason"
        }
      }
    ]
  })
}
