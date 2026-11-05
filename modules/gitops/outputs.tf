output "role_arns" {
  description = "Pod Identity roles of the GitOps workloads."
  value = {
    argocd_ecr         = aws_iam_role.argocd_ecr.arn
    image_updater      = aws_iam_role.image_updater.arn
    frontend_publisher = aws_iam_role.frontend_publisher.arn
    lb_controller      = aws_iam_role.lb_controller.arn
  }
}
