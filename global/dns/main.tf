resource "aws_route53_zone" "this" {
  name = var.root_domain

  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Name = var.root_domain
  }
}
