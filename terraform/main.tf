data "azurerm_resource_group" "existing" {
  name = var.resource_group_name
}

data "azurerm_container_registry" "existing" {
  name                = var.registry_name
  resource_group_name = var.registry_resource_group_name
}

data "azapi_resource" "environment" {
  type                   = "Microsoft.App/managedEnvironments@2025-01-01"
  parent_id              = data.azurerm_resource_group.existing.id
  name                   = var.environment_name
  response_export_values = ["identity", "properties.workloadProfiles"]
}

locals {
  app_name       = "llamacpp"
  profile_name   = "gpu-a100"
  profile_type   = "Consumption-GPU-NC24-A100"
  storage_name   = "llamacpp-files"
  mount_path     = "/models"
  profiles       = try(data.azapi_resource.environment.output.properties.workloadProfiles, null) == null ? [] : data.azapi_resource.environment.output.properties.workloadProfiles
  matching       = [for p in local.profiles : p if lower(p.name) == lower(local.profile_name)]
  identity_ids   = try(keys(data.azapi_resource.environment.output.identity.userAssignedIdentities), [])
  identity_type  = length(local.identity_ids) > 0 ? "SystemAssigned, UserAssigned" : "SystemAssigned"
  profile_to_add = { name = local.profile_name, workloadProfileType = local.profile_type }
}

resource "azapi_update_resource" "environment" {
  type        = "Microsoft.App/managedEnvironments@2025-01-01"
  resource_id = data.azapi_resource.environment.id
  body = {
    identity = {
      type                   = local.identity_type
      userAssignedIdentities = { for id in local.identity_ids : id => {} }
    }
    properties = {
      workloadProfiles = concat(local.profiles, length(local.matching) == 0 ? [local.profile_to_add] : [])
    }
  }
  response_export_values = ["identity.principalId"]

  lifecycle {
    precondition {
      condition     = length(local.profiles) > 0
      error_message = "The existing Container Apps environment must support workload profiles."
    }
    precondition {
      condition     = alltrue([for p in local.matching : lower(p.workloadProfileType) == lower(local.profile_type)])
      error_message = "The existing gpu-a100 workload profile has a different type."
    }
  }
}

resource "azapi_resource" "storage_account" {
  type                      = "Microsoft.Storage/storageAccounts@2025-08-01"
  name                      = var.storage_account_name
  parent_id                 = data.azurerm_resource_group.existing.id
  location                  = data.azurerm_resource_group.existing.location
  schema_validation_enabled = false
  body = {
    kind = "StorageV2"
    sku  = { name = "Standard_LRS" }
    properties = {
      azureFilesIdentityBasedAuthentication = {
        smbOAuthSettings = { isSmbOAuthEnabled = true }
      }
    }
  }
}

resource "azapi_resource" "share" {
  type      = "Microsoft.Storage/storageAccounts/fileServices/shares@2024-01-01"
  name      = local.app_name
  parent_id = "${azapi_resource.storage_account.id}/fileServices/default"
  body = {
    properties = { enabledProtocols = "SMB" }
  }
}

resource "azurerm_role_assignment" "storage_access" {
  scope                            = azapi_resource.storage_account.id
  role_definition_name             = "Storage File Data SMB MI Admin"
  principal_id                     = azapi_update_resource.environment.output.identity.principalId
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azapi_resource" "environment_storage" {
  type                      = "Microsoft.App/managedEnvironments/storages@2026-03-02-preview"
  name                      = local.storage_name
  parent_id                 = data.azapi_resource.environment.id
  schema_validation_enabled = false
  body = {
    properties = {
      azureFile = {
        accountName = var.storage_account_name
        shareName   = azapi_resource.share.name
        accessMode  = "ReadWrite"
        identity    = "system"
      }
    }
  }
  depends_on = [azurerm_role_assignment.storage_access]
}

resource "azurerm_user_assigned_identity" "registry" {
  name                = "llamacpp-acr-pull"
  resource_group_name = data.azurerm_resource_group.existing.name
  location            = data.azurerm_resource_group.existing.location
}

resource "azurerm_role_assignment" "registry_pull" {
  scope                            = data.azurerm_container_registry.existing.id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_user_assigned_identity.registry.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azapi_resource" "app" {
  type      = "Microsoft.App/containerApps@2025-01-01"
  name      = local.app_name
  parent_id = data.azurerm_resource_group.existing.id
  location  = data.azapi_resource.environment.location
  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.registry.id]
  }
  body = {
    properties = {
      environmentId       = data.azapi_resource.environment.id
      workloadProfileName = local.profile_name
      configuration = {
        secrets = [{
          name        = "llamacpp-api-key"
          keyVaultUrl = var.llamacpp_api_key_secret_url
          identity    = azurerm_user_assigned_identity.registry.id
        }]
        ingress = {
          external      = false
          allowInsecure = false
          targetPort    = 8080
          transport     = "http"
        }
        registries = [{
          server   = data.azurerm_container_registry.existing.login_server
          identity = azurerm_user_assigned_identity.registry.id
        }]
      }
      template = {
        containers = [{
          name  = local.app_name
          image = "${data.azurerm_container_registry.existing.login_server}/llamacpp:cuda-server"
          env   = [{ name = "LLAMA_API_KEY", secretRef = "llamacpp-api-key" }]
          args  = ["--model", "${local.mount_path}/${var.model_filename}", "--host", "0.0.0.0", "--port", "8080", "--n-gpu-layers", "auto"]
          resources = {
            cpu    = 24
            memory = "220Gi"
          }
          volumeMounts = [{ volumeName = local.storage_name, mountPath = local.mount_path }]
        }]
        volumes = [{
          name        = local.storage_name
          storageType = "AzureFile"
          storageName = local.storage_name
        }]
        scale = {
          minReplicas = 0
          maxReplicas = 1
          rules = [{
            name = "http-requests"
            http = { metadata = { concurrentRequests = "1" } }
          }]
        }
      }
    }
  }
  response_export_values = ["properties.configuration.ingress.fqdn"]
  depends_on = [
    azapi_update_resource.environment,
    azapi_resource.environment_storage,
    azurerm_role_assignment.registry_pull,
  ]
}
