output "resource_group" {
  value = azurerm_resource_group.rg.name
}

output "cluster_name" {
  value = azurerm_kubernetes_cluster.aks.name
}

output "upgrade_events_queue" {
  description = "Read with: az storage message peek --auth-mode login --account-name <acct> -q aks-upgrade-events"
  value = {
    account = azurerm_storage_account.events.name
    queue   = azurerm_storage_queue.upgrade_events.name
  }
}
