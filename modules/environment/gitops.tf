# AWS access for the GitOps workloads in this environment's cluster. All
# use EKS Pod Identity (no static keys); the Kubernetes side is installed by
# .github/scripts/argocd-bootstrap.sh after Apply infrastructure.
#
#   argocd/argocd-ecr-token              mints the 12-hour ECR token Argo CD uses
#                                        to pull its deploy bundle (no stored key)
#   argocd/argocd-image-updater          reads ECR to find new release images
#   axoview/axoview-frontend-publisher   Argo CD sync Job: copies the frontend
#                                        image's files to the bucket and
#                                        invalidates CloudFront
#   kube-system/aws-load-balancer-controller  registers the API pods in the
#                                        ALB's target group (TargetGroupBinding)
#
# Associations are plain AWS resources: they need neither the namespace nor
# the service account to exist, and are deleted with the cluster.

locals {
  pod_identity_trust = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role" "argocd_ecr" {
  name               = "${local.name}-argocd-ecr"
  assume_role_policy = local.pod_identity_trust
}

resource "aws_iam_role_policy" "argocd_ecr" {
  name = "${local.name}-argocd-ecr-read"
  role = aws_iam_role.argocd_ecr.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EcrLogin"
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Sid    = "ReadDeployBundle"
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:DescribeImages",
          "ecr:GetDownloadUrlForLayer",
        ]
        # bootstrap/artifacts: the OCI deploy bundles (deploy/k8s per environment).
        Resource = "arn:${data.aws_partition.current.partition}:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/${var.project_name}-deploy"
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "argocd_ecr" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "argocd"
  service_account = "argocd-ecr-token"
  role_arn        = aws_iam_role.argocd_ecr.arn

  depends_on = [aws_eks_addon.pod_identity]
}

resource "aws_iam_role" "image_updater" {
  name               = "${local.name}-image-updater"
  assume_role_policy = local.pod_identity_trust
}

resource "aws_iam_role_policy" "image_updater" {
  name = "${local.name}-image-updater-ecr-read"
  role = aws_iam_role.image_updater.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EcrLogin"
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        Sid    = "ReadReleaseImages"
        Effect = "Allow"
        Action = [
          "ecr:BatchGetImage",
          "ecr:DescribeImages",
          "ecr:GetDownloadUrlForLayer",
          "ecr:ListImages",
        ]
        # axoview-backend and axoview-frontend (bootstrap/artifacts).
        Resource = "arn:${data.aws_partition.current.partition}:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/${var.project_name}-*"
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "image_updater" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "argocd"
  service_account = "argocd-image-updater"
  role_arn        = aws_iam_role.image_updater.arn

  depends_on = [aws_eks_addon.pod_identity]
}

resource "aws_iam_role" "frontend_publisher" {
  name               = "${local.name}-frontend-publisher"
  assume_role_policy = local.pod_identity_trust
}

resource "aws_iam_role_policy" "frontend_publisher" {
  name = "${local.name}-frontend-publish"
  role = aws_iam_role.frontend_publisher.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListFrontendBucket"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = aws_s3_bucket.frontend.arn
      },
      {
        Sid      = "WriteFrontendObjects"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.frontend.arn}/*"
      },
      {
        Sid      = "InvalidateEntryPoints"
        Effect   = "Allow"
        Action   = ["cloudfront:CreateInvalidation", "cloudfront:GetInvalidation"]
        Resource = aws_cloudfront_distribution.this.arn
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "frontend_publisher" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "axoview"
  service_account = "axoview-frontend-publisher"
  role_arn        = aws_iam_role.frontend_publisher.arn

  depends_on = [aws_eks_addon.pod_identity]
}

# AWS Load Balancer Controller (kube-system/aws-load-balancer-controller,
# installed by argocd-bootstrap.sh): only its TargetGroupBinding feature is
# used, to keep the API pod IPs registered in the Terraform-owned target group
# (edge.tf). It may read load balancer and network state and register targets
# in that one group; it has no permission to create or change load balancers,
# target groups, listeners or security groups, so nothing it does can leave AWS
# resources behind that block a destroy.
resource "aws_iam_role" "lb_controller" {
  name               = "${local.name}-lb-controller"
  assume_role_policy = local.pod_identity_trust
}

resource "aws_iam_role_policy" "lb_controller" {
  name = "${local.name}-lb-controller-targets"
  role = aws_iam_role.lb_controller.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ReadLoadBalancingAndNetwork"
        Effect = "Allow"
        Action = [
          "ec2:DescribeAvailabilityZones",
          "ec2:DescribeInstances",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeSubnets",
          "ec2:DescribeTags",
          "ec2:DescribeVpcs",
          "elasticloadbalancing:DescribeListeners",
          "elasticloadbalancing:DescribeLoadBalancers",
          "elasticloadbalancing:DescribeTags",
          "elasticloadbalancing:DescribeTargetGroupAttributes",
          "elasticloadbalancing:DescribeTargetGroups",
          "elasticloadbalancing:DescribeTargetHealth",
        ]
        Resource = "*"
      },
      {
        Sid      = "RegisterApiPods"
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:RegisterTargets", "elasticloadbalancing:DeregisterTargets"]
        Resource = [aws_lb_target_group.api_pods.arn, aws_lb_target_group.api_canary.arn]
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "lb_controller" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.lb_controller.arn

  depends_on = [aws_eks_addon.pod_identity]
}
