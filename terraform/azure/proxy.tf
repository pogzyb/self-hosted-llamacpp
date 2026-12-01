resource "azurerm_user_assigned_identity" "proxy" {
  name                = "${var.project_prefix}-proxy-identity"
  resource_group_name = data.azurerm_resource_group.existing.name
  location            = data.azurerm_resource_group.existing.location
}

resource "azapi_resource" "function_storage" {
  type      = "Microsoft.Storage/storageAccounts@2024-01-01"
  name      = var.storage_account_name_proxy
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

resource "azapi_resource" "function_app" {
  type      = "Microsoft.App/containerApps@2025-07-01"
  name      = "${var.project_prefix}-proxy"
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
          name  = "${var.project_prefix}-proxy"
          image = var.proxy_image
          env = [
            { name = "AzureWebJobsStorage__accountName", value = var.storage_account_name_proxy },
            { name = "AzureWebJobsStorage__credential", value = "managedidentity" },
            { name = "AzureWebJobsStorage__clientId", value = azurerm_user_assigned_identity.proxy.client_id },
            { name = "API_KEY", secretRef = "proxy-api-key" },
            { name = "LLAMACPP_API_KEY", secretRef = "llamacpp-api-key" },
            { name = "LLAMACPP_ENDPOINT", value = "https://${azapi_resource.app.output.properties.configuration.ingress.fqdn}" },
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
    azapi_resource_action.environment,
    azurerm_role_assignment.function_storage,
    azurerm_role_assignment.secret_access,
    azurerm_key_vault_access_policy.secret_access,
  ]

  lifecycle {
    precondition {
      condition     = lower("${local.secret_vaults.proxy}/${local.secret_names.proxy}") != lower("${local.secret_vaults.llamacpp}/${local.secret_names.llamacpp}")
      error_message = "The proxy and backend API keys must use different Key Vault secrets."
    }
  }
}
