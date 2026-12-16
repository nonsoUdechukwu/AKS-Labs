terraform {
  required_version = ">= 1.6"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "azurerm" {
  features {}
}

resource "random_string" "suffix" {
  length  = 5
  upper   = false
  special = false
}

locals {
  name = "${var.prefix}-${random_string.suffix.result}"
}

resource "azurerm_resource_group" "rg" {
  name     = "rg-${local.name}"
  location = var.location
}

resource "azurerm_log_analytics_workspace" "law" {
  name                = "law-${local.name}"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
}

resource "azurerm_kubernetes_cluster" "aks" {
  name                = "aks-${local.name}"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  dns_prefix          = local.name
  kubernetes_version  = var.kubernetes_version
  sku_tier            = "Standard" # uptime SLA; required for production upgrade guarantees

  # ── Layer 1: what gets upgraded, and how fast ────────────────────────────
  automatic_upgrade_channel = var.automatic_upgrade_channel == "none" ? null : var.automatic_upgrade_channel
  node_os_upgrade_channel   = var.node_os_upgrade_channel

  # ── Layer 2: when it's allowed to happen ─────────────────────────────────
  # Kubernetes version upgrades: every other Sunday night, 6h window.
  maintenance_window_auto_upgrade {
    frequency   = "Weekly"
    interval    = 2
    day_of_week = "Sunday"
    start_time  = "01:00"
    utc_offset  = var.utc_offset
    duration    = 6

    dynamic "not_allowed" {
      for_each = var.change_freeze
      content {
        start = not_allowed.value.start
        end   = not_allowed.value.end
      }
    }
  }

  # Node OS images: weekly, Tuesday night, 4h window (AKS minimum for auto-upgrade).
  maintenance_window_node_os {
    frequency   = "Weekly"
    interval    = 1
    day_of_week = "Tuesday"
    start_time  = "01:00"
    utc_offset  = var.utc_offset
    duration    = 4

    dynamic "not_allowed" {
      for_each = var.change_freeze
      content {
        start = not_allowed.value.start
        end   = not_allowed.value.end
      }
    }
  }

  # ── Layer 3: how each node is replaced ───────────────────────────────────
  default_node_pool {
    name                         = "system"
    vm_size                      = var.system_vm_size
    node_count                   = 3
    zones                        = ["1", "2", "3"]
    only_critical_addons_enabled = true
    os_sku                       = "AzureLinux3"
    temporary_name_for_rotation  = "systemtmp"

    upgrade_settings {
      max_surge                     = "33%"
      drain_timeout_in_minutes      = 30
      node_soak_duration_in_minutes = 5
      undrainable_node_behavior     = "Cordon"
    }
  }

  identity {
    type = "SystemAssigned"
  }

  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
  }

  oms_agent {
    log_analytics_workspace_id      = azurerm_log_analytics_workspace.law.id
    msi_auth_for_monitoring_enabled = true
  }

  lifecycle {
    # With an auto-upgrade channel AKS owns the patch version; don't fight it.
    ignore_changes = [kubernetes_version, default_node_pool[0].orchestrator_version]
  }
}

resource "azurerm_kubernetes_cluster_node_pool" "apps" {
  name                  = "apps"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.aks.id
  vm_size               = var.user_vm_size
  os_sku                = "AzureLinux3"
  zones                 = ["1", "2", "3"]
  auto_scaling_enabled  = true
  min_count             = 3
  max_count             = 12

  # App pool: surge more for speed, soak longer so readiness/SLO alerts can fire
  # before the next batch is drained.
  upgrade_settings {
    max_surge                     = "50%"
    drain_timeout_in_minutes      = 15
    node_soak_duration_in_minutes = 10
    undrainable_node_behavior     = "Cordon"
  }

  lifecycle {
    ignore_changes = [orchestrator_version]
  }
}

# ── Layer 4: know what's coming ─────────────────────────────────────────────
# AKS publishes lifecycle events (new version available, support ending,
# node pool rolling started/succeeded/failed) to Event Grid.
resource "azurerm_eventgrid_system_topic" "aks" {
  name                = "egt-${local.name}"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  source_resource_id  = azurerm_kubernetes_cluster.aks.id
  topic_type          = "Microsoft.ContainerService.ManagedClusters"

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_storage_account" "events" {
  name                            = substr(replace("st${local.name}", "-", ""), 0, 24)
  location                        = azurerm_resource_group.rg.location
  resource_group_name             = azurerm_resource_group.rg.name
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  allow_nested_items_to_be_public = false
}

resource "azurerm_storage_queue" "upgrade_events" {
  name               = "aks-upgrade-events"
  storage_account_id = azurerm_storage_account.events.id
}

resource "azurerm_eventgrid_system_topic_event_subscription" "upgrades" {
  name                = "aks-upgrade-lifecycle"
  system_topic        = azurerm_eventgrid_system_topic.aks.name
  resource_group_name = azurerm_resource_group.rg.name

  included_event_types = [
    "Microsoft.ContainerService.NewKubernetesVersionAvailable",
    "Microsoft.ContainerService.ClusterSupportEnding",
    "Microsoft.ContainerService.ClusterSupportEnded",
    "Microsoft.ContainerService.NodePoolRollingStarted",
    "Microsoft.ContainerService.NodePoolRollingSucceeded",
    "Microsoft.ContainerService.NodePoolRollingFailed",
  ]

  delivery_identity {
    type = "SystemAssigned"
  }

  storage_queue_endpoint {
    storage_account_id = azurerm_storage_account.events.id
    queue_name         = azurerm_storage_queue.upgrade_events.name
  }

  depends_on = [azurerm_role_assignment.eventgrid_to_queue]
}

resource "azurerm_role_assignment" "eventgrid_to_queue" {
  scope                = azurerm_storage_account.events.id
  role_definition_name = "Storage Queue Data Message Sender"
  principal_id         = azurerm_eventgrid_system_topic.aks.identity[0].principal_id
}
