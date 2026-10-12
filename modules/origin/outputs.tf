output "certificate_arn" {
  value = aws_acm_certificate_validation.origin.certificate_arn
}
