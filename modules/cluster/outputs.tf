output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  value = aws_eks_cluster.this.endpoint
}

output "cluster_security_group_id" {
  value = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
}

output "pod_identity_cluster_name" {
  description = "The cluster name, known only once the Pod Identity agent add-on exists: Pod Identity associations made with it wait for the agent."
  value       = aws_eks_cluster.this.name

  depends_on = [aws_eks_addon.pod_identity]
}

output "application_log_group_name" {
  value = aws_cloudwatch_log_group.container_insights["application"].name
}
