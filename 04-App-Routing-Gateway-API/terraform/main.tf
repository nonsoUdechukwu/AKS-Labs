terraform {
  required_version = ">= 1.9.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.11.0"
    }
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.0"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

provider "azapi" {
  subscription_id = var.subscription_id
}

data "azurerm_client_config" "current" {}

resource "azurerm_resource_group" "lab" {
  name     = var.resource_group_name
  location = var.location
}

resource "azurerm_dns_zone" "lab" {
  name                = var.zone_name
  resource_group_name = azurerm_resource_group.lab.name
}

resource "azurerm_key_vault" "lab" {
  name                       = var.vault_name
  location                   = azurerm_resource_group.lab.location
  resource_group_name        = azurerm_resource_group.lab.name
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  soft_delete_retention_days = 7
  purge_protection_enabled   = false
}

resource "azurerm_kubernetes_cluster" "lab" {
  name                = var.cluster_name
  location            = azurerm_resource_group.lab.location
  resource_group_name = azurerm_resource_group.lab.name
  dns_prefix          = var.cluster_name

  default_node_pool {
    name       = "system"
    node_count = 2
    vm_size    = var.node_vm_size
  }

  identity {
    type = "SystemAssigned"
  }

  node_provisioning_profile {
    mode = "Manual"
  }

  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  key_vault_secrets_provider {
    secret_rotation_enabled  = true
    secret_rotation_interval = "2m"
  }

  web_app_routing {
    dns_zone_ids             = []
    default_nginx_controller = "None"
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    load_balancer_sku   = "standard"
  }
}

resource "azapi_update_resource" "gateway_api" {
  type        = "Microsoft.ContainerService/managedClusters@2026-03-01"
  resource_id = azurerm_kubernetes_cluster.lab.id
  body = {
    properties = {
      ingressProfile = {
        gatewayAPI = { installation = "Standard" }
        webAppRouting = {
          gatewayAPIImplementations = {
            appRoutingIstio = { mode = "Enabled" }
          }
        }
      }
    }
  }
}

resource "azurerm_user_assigned_identity" "dns" {
  name                = "${var.cluster_name}-dns"
  location            = azurerm_resource_group.lab.location
  resource_group_name = azurerm_resource_group.lab.name
}

resource "azurerm_user_assigned_identity" "tls" {
  name                = "${var.cluster_name}-tls"
  location            = azurerm_resource_group.lab.location
  resource_group_name = azurerm_resource_group.lab.name
}

resource "azurerm_federated_identity_credential" "dns" {
  name                      = "gateway-lab-dns"
  user_assigned_identity_id = azurerm_user_assigned_identity.dns.id
  issuer                    = azurerm_kubernetes_cluster.lab.oidc_issuer_url
  subject                   = "system:serviceaccount:gateway-lab:gateway-dns"
  audience                  = ["api://AzureADTokenExchange"]
}

resource "azurerm_federated_identity_credential" "tls" {
  name                      = "gateway-lab-tls"
  user_assigned_identity_id = azurerm_user_assigned_identity.tls.id
  issuer                    = azurerm_kubernetes_cluster.lab.oidc_issuer_url
  subject                   = "system:serviceaccount:gateway-lab:gateway-tls"
  audience                  = ["api://AzureADTokenExchange"]
}

resource "azurerm_role_assignment" "dns" {
  scope                = azurerm_dns_zone.lab.id
  role_definition_name = "DNS Zone Contributor"
  principal_id         = azurerm_user_assigned_identity.dns.principal_id
}

resource "azurerm_role_assignment" "tls" {
  scope                = azurerm_key_vault.lab.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.tls.principal_id
}

resource "azurerm_role_assignment" "certificate_operator" {
  scope                = azurerm_key_vault.lab.id
  role_definition_name = "Key Vault Certificates Officer"
  principal_id         = var.certificate_operator_object_id
}
