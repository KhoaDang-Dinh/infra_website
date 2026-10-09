output "zone_id" {
  value = aws_route53_zone.this.zone_id
}

output "name_servers" {
  description = "Set these four nameservers at the domain registrar."
  value       = aws_route53_zone.this.name_servers
}

output "root_domain" {
  value = var.root_domain
}
