output "resource_group" {
  value = azurerm_resource_group.lab.name
}
output "cluster" {
  value = azurerm_kubernetes_cluster.lab.name
}
output "vault_name" {
  value = azurerm_key_vault.lab.name
}
output "zone_name" {
  value = azurerm_dns_zone.lab.name
}
output "zone_id" {
  value = azurerm_dns_zone.lab.id
}
output "name_servers" {
  value = azurerm_dns_zone.lab.name_servers
}
output "dns_client_id" {
  value = azurerm_user_assigned_identity.dns.client_id
}
output "tls_client_id" {
  value = azurerm_user_assigned_identity.tls.client_id
}
