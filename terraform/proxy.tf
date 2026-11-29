resource "azurerm_user_assigned_identity" "proxy" {
  name                = "${var.function_app_name}-identity"
  resource_group_name = data.azurerm_resource_group.existing.name
  location            = data.azurerm_resource_group.existing.location
}

resource "azapi_resource" "function_storage" {
  type      = "Microsoft.Storage/storageAccounts@2024-01-01"
  name      = var.function_storage_account_name
  parent_id = data.azurerm_resource_group.existing.id
  location  = data.azurerm_resource_group.existing.location
  body = {
    kind = "StorageV2"
    sku  = { name = "Standard_LRS" }
    properties = {
      allowBlobPublicAccess = false
      allowSharedKeyAccess  = false
      minimumTlsVersion     = "TLS1_2"
    }
  }
}

resource "azurerm_role_assignment" "function_storage" {
  scope                            = azapi_resource.function_storage.id
  role_definition_name             = "Storage Blob Data Owner"
  principal_id                     = azurerm_user_assigned_identity.proxy.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azurerm_role_assignment" "proxy_registry_pull" {
  scope                            = data.azurerm_container_registry.existing.id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_user_assigned_identity.proxy.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azapi_resource" "function_app" {
  type      = "Microsoft.App/containerApps@2025-07-01"
  name      = var.function_app_name
  parent_id = data.azurerm_resource_group.existing.id
  location  = data.azapi_resource.environment.location

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.proxy.id]
  }

  body = {
    kind = "functionapp"
    properties = {
      environmentId       = data.azapi_resource.environment.id
      workloadProfileName = "Consumption"
      configuration = {
        activeRevisionsMode = "Single"
        ingress = {
          external      = true
          allowInsecure = false
          targetPort    = 80
          transport     = "http"
        }
        registries = [{
          server   = data.azurerm_container_registry.existing.login_server
          identity = azurerm_user_assigned_identity.proxy.id
        }]
        secrets = [
          {
            name        = "proxy-api-key"
            keyVaultUrl = var.proxy_api_key_secret_url
            identity    = azurerm_user_assigned_identity.proxy.id
          },
          {
            name        = "llamacpp-api-key"
            keyVaultUrl = var.llamacpp_api_key_secret_url
            identity    = azurerm_user_assigned_identity.proxy.id
          },
        ]
      }
      template = {
        containers = [{
          name  = var.function_app_name
          image = "${data.azurerm_container_registry.existing.login_server}/llamacpp:proxy"
          env = [
            { name = "AzureWebJobsStorage__accountName", value = var.function_storage_account_name },
            { name = "AzureWebJobsStorage__credential", value = "managedidentity" },
            { name = "AzureWebJobsStorage__clientId", value = azurerm_user_assigned_identity.proxy.client_id },
            { name = "API_KEY", secretRef = "proxy-api-key" },
            { name = "INFERENCE_API_KEY", secretRef = "llamacpp-api-key" },
            { name = "INFERENCE_ENDPOINT", value = "https://${azapi_resource.app.output.properties.configuration.ingress.fqdn}" },
          ]
          resources = {
            cpu    = 0.5
            memory = "1Gi"
          }
        }]
        scale = {
          minReplicas = 0
          maxReplicas = 10
        }
      }
    }
  }
  response_export_values = ["properties.configuration.ingress.fqdn"]
  depends_on = [
    azapi_update_resource.environment,
    azurerm_role_assignment.function_storage,
    azurerm_role_assignment.proxy_registry_pull,
  ]

  lifecycle {
    precondition {
      condition     = var.proxy_api_key_secret_url != var.llamacpp_api_key_secret_url
      error_message = "The proxy and backend API keys must use different Key Vault secrets."
    }
  }
}
