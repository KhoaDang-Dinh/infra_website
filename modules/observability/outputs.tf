output "alerts_topic_arn" {
  description = "SNS topic every regional alarm notifies."
  value       = aws_sns_topic.alerts.arn
}
