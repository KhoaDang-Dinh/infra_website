output "api_load_balancer_arn_suffix" {
  value = aws_lb.api.arn_suffix
}

output "api_listener_arn" {
  value = aws_lb_listener.https.arn
}

output "api_target_group_arn" {
  value = aws_lb_target_group.api_pods.arn
}

output "api_target_group_arn_suffix" {
  value = aws_lb_target_group.api_pods.arn_suffix
}

output "api_canary_target_group_arn" {
  value = aws_lb_target_group.api_canary.arn
}

output "api_canary_target_group_arn_suffix" {
  value = aws_lb_target_group.api_canary.arn_suffix
}

output "cloudfront_distribution_id" {
  value = aws_cloudfront_distribution.this.id
}

output "cloudfront_distribution_arn" {
  value = aws_cloudfront_distribution.this.arn
}

output "cloudfront_domain_name" {
  value = aws_cloudfront_distribution.this.domain_name
}

output "canary_param_root" {
  value = local.canary_param_root
}

output "traffic_athena_workgroup" {
  description = "Athena workgroup with the saved traffic queries (CloudFront access logs)."
  value       = aws_athena_workgroup.traffic.name
}

output "traffic_logs_bucket" {
  value = aws_s3_bucket.traffic.bucket
}
