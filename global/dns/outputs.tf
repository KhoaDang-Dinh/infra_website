output "zone_id" {
  value = local.zone_id
}

output "zone_managed_by_terraform" {
  description = "false when the stack adopted a hosted zone that existed before it."
  value       = var.existing_zone_id == null
}

output "name_servers" {
  description = "The domain's nameservers at the registrar must be exactly these four."
  value       = local.name_servers
}

output "root_domain" {
  value = var.root_domain
}
