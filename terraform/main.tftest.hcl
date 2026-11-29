mock_provider "azurerm" {}
mock_provider "azapi" {}

variables {
  model_filename                = "model.gguf"
  api_key_secret_url            = "https://example.vault.azure.net/secrets/llama-key"
  proxy_api_key_secret_url      = "https://example.vault.azure.net/secrets/proxy-key"
  registry_resource_group_name  = "registry-rg"
  function_app_name             = "llamacpp-proxy-test"
  function_storage_account_name = "llamaproxyteststorage"
}

override_data {
  target = data.azurerm_resource_group.existing
  values = {
    id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus"
    location = "westus3"
  }
}

override_data {
  target = data.azurerm_container_registry.existing
  values = {
    id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/registry-rg/providers/Microsoft.ContainerRegistry/registries/images"
    login_server = "images.azurecr.io"
  }
}

override_resource {
  target = azapi_resource.storage_account
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.Storage/storageAccounts/llamacppwu3"
  }
}

override_resource {
  target = azapi_update_resource.environment
  values = {
    output = { identity = { principalId = "00000000-0000-0000-0000-000000000001" } }
  }
}

override_resource {
  target = azurerm_user_assigned_identity.registry
  values = {
    id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.ManagedIdentity/userAssignedIdentities/hfserve-acr-pull"
    principal_id = "00000000-0000-0000-0000-000000000002"
  }
}

override_resource {
  target = azapi_resource.app
  values = {
    output = { properties = { configuration = { ingress = { fqdn = "example.azurecontainerapps.io" } } } }
  }
}

override_resource {
  target = azapi_resource.function_storage
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.Storage/storageAccounts/llamaproxyteststorage"
  }
}

override_resource {
  target = azurerm_user_assigned_identity.proxy
  values = {
    id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.ManagedIdentity/userAssignedIdentities/proxy"
    principal_id = "00000000-0000-0000-0000-000000000003"
    client_id    = "00000000-0000-0000-0000-000000000004"
  }
}

override_resource {
  target = azapi_resource.function_app
  values = {
    output = { properties = { configuration = { ingress = { fqdn = "proxy.azurecontainerapps.io" } } } }
  }
}

run "preserve_environment" {
  command = plan

  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.App/managedEnvironments/acagpus"
      location = "westus3"
      output = {
        identity = {
          userAssignedIdentities = {
            "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.ManagedIdentity/userAssignedIdentities/existing" = {}
          }
        }
        properties = {
          workloadProfiles = [{ name = "Consumption", workloadProfileType = "Consumption" }]
        }
      }
    }
  }

  assert {
    condition     = length(azapi_update_resource.environment.body.properties.workloadProfiles) == 2 && azapi_update_resource.environment.body.properties.workloadProfiles[0].name == "Consumption" && azapi_update_resource.environment.body.properties.workloadProfiles[1].workloadProfileType == "Consumption-GPU-NC24-A100"
    error_message = "The existing workload profile must be preserved while the GPU profile is added."
  }
  assert {
    condition     = azapi_update_resource.environment.body.identity.type == "SystemAssigned, UserAssigned" && length(azapi_update_resource.environment.body.identity.userAssignedIdentities) == 1
    error_message = "The existing user-assigned identity must be preserved."
  }
  assert {
    condition     = azapi_resource.app.body.properties.template.containers[0].args[1] == "/models/model.gguf" && azapi_resource.environment_storage.body.properties.azureFile.identity == "system"
    error_message = "The model and managed-identity mount must match the script."
  }
  assert {
    condition     = !azapi_resource.app.body.properties.configuration.ingress.external && azapi_resource.app.body.properties.environmentId == azapi_resource.function_app.body.properties.environmentId
    error_message = "The backend must use internal ingress in the proxy's environment."
  }
  assert {
    condition     = azapi_resource.function_app.body.kind == "functionapp" && azapi_resource.function_app.body.properties.workloadProfileName == "Consumption" && azapi_resource.function_app.body.properties.template.containers[0].image == "images.azurecr.io/llamacpp:proxy" && azapi_resource.function_app.body.properties.template.containers[0].env[5].value == "https://example.azurecontainerapps.io"
    error_message = "The function must use the proxy image, Consumption profile, and backend endpoint."
  }
  assert {
    condition     = azapi_resource.function_app.body.properties.configuration.ingress.external && !azapi_resource.function_app.body.properties.configuration.ingress.allowInsecure && azapi_resource.function_app.body.properties.configuration.ingress.targetPort == 8888
    error_message = "The function must use public HTTPS ingress to port 8888."
  }
  assert {
    condition     = azapi_resource.function_app.body.properties.configuration.secrets[0].keyVaultUrl == "https://example.vault.azure.net/secrets/proxy-key" && azapi_resource.function_app.body.properties.configuration.secrets[1].keyVaultUrl == "https://example.vault.azure.net/secrets/llama-key" && azapi_resource.function_app.body.properties.template.containers[0].env[3].secretRef == "proxy-api-key" && azapi_resource.function_app.body.properties.template.containers[0].env[4].secretRef == "llamacpp-api-key"
    error_message = "Both API keys must be supplied through Key Vault-backed container app secrets."
  }
  assert {
    condition     = azapi_resource.function_app.body.properties.configuration.registries[0].identity == azurerm_user_assigned_identity.proxy.id && azurerm_role_assignment.proxy_registry_pull.principal_id == azurerm_user_assigned_identity.proxy.principal_id && azurerm_role_assignment.function_storage.principal_id == azurerm_user_assigned_identity.proxy.principal_id && azapi_resource.function_app.body.properties.template.containers[0].env[2].value == azurerm_user_assigned_identity.proxy.client_id
    error_message = "The proxy identity must be used for registry and host storage access."
  }
  assert {
    condition     = azapi_resource.function_app.body.properties.template.scale.minReplicas == 0 && azapi_resource.function_app.body.properties.template.scale.maxReplicas == 10 && output.function_hostname == "proxy.azurecontainerapps.io"
    error_message = "The proxy must scale from zero and expose its Container App hostname."
  }
}

run "reject_incompatible_profile" {
  command = plan

  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.App/managedEnvironments/acagpus"
      location = "westus3"
      output = {
        properties = {
          workloadProfiles = [{ name = "gpu-a100", workloadProfileType = "WrongType" }]
        }
      }
    }
  }

  expect_failures = [azapi_update_resource.environment]
}

run "reuse_existing_profile" {
  command = plan

  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.App/managedEnvironments/acagpus"
      location = "westus3"
      output = {
        properties = {
          workloadProfiles = [
            { name = "Consumption", workloadProfileType = "Consumption" },
            { name = "gpu-a100", workloadProfileType = "Consumption-GPU-NC24-A100" },
          ]
        }
      }
    }
  }

  assert {
    condition     = length(azapi_update_resource.environment.body.properties.workloadProfiles) == 2 && azapi_update_resource.environment.body.identity.type == "SystemAssigned"
    error_message = "The existing GPU profile must not be duplicated."
  }
}

run "reject_nested_model" {
  command = plan
  variables {
    model_filename = "nested/model.gguf"
  }
  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.App/managedEnvironments/acagpus"
      location = "westus3"
      output = {
        properties = {
          workloadProfiles = [{ name = "Consumption", workloadProfileType = "Consumption" }]
        }
      }
    }
  }
  expect_failures = [var.model_filename]
}

run "reject_same_secret" {
  command = plan
  variables {
    proxy_api_key_secret_url = "https://example.vault.azure.net/secrets/llama-key"
  }
  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.App/managedEnvironments/acagpus"
      location = "westus3"
      output = {
        properties = {
          workloadProfiles = [{ name = "Consumption", workloadProfileType = "Consumption" }]
        }
      }
    }
  }
  expect_failures = [azapi_resource.function_app]
}

run "reject_invalid_proxy_name" {
  command = plan
  variables {
    function_app_name = "Proxy--App"
  }
  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-acagpus/providers/Microsoft.App/managedEnvironments/acagpus"
      location = "westus3"
      output = {
        properties = {
          workloadProfiles = [{ name = "Consumption", workloadProfileType = "Consumption" }]
        }
      }
    }
  }
  expect_failures = [var.function_app_name]
}
