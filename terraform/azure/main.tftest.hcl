mock_provider "azurerm" {}
mock_provider "azapi" {}

variables {
  model_filename                 = "model.gguf"
  llamacpp_api_key_secret_url    = "https://example.vault.azure.net/secrets/llama-key"
  proxy_api_key_secret_url       = "https://example.vault.azure.net/secrets/proxy-key"
  storage_account_name_proxy     = "llamaproxyteststorage"
}

override_data {
  target = data.azurerm_resource_group.existing
  values = {
    id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test"
    name     = "test"
    location = "westus3"
  }
}

override_data {
  target = data.azapi_resource.environment
  values = {
    id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.App/managedEnvironments/test"
    location = "westus3"
    output = {
      identity = { principalId = "00000000-0000-0000-0000-000000000001" }
      properties = {
        workloadProfiles = [{ name = "Consumption", workloadProfileType = "Consumption" }]
      }
    }
  }
}

override_resource {
  target = azapi_update_resource.environment
  values = {
    output = { identity = { principalId = "00000000-0000-0000-0000-000000000001" } }
  }
}

override_resource {
  target = azurerm_user_assigned_identity.server
  values = {
    id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/server"
    principal_id = "00000000-0000-0000-0000-000000000002"
  }
}

override_resource {
  target = azurerm_user_assigned_identity.proxy
  values = {
    id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/proxy"
    principal_id = "00000000-0000-0000-0000-000000000003"
    client_id    = "00000000-0000-0000-0000-000000000004"
  }
}

override_resource {
  target = azapi_resource.app
  values = {
    output = { properties = { configuration = { ingress = { fqdn = "llama.internal.azurecontainerapps.io" } } } }
  }
}

override_resource {
  target = azapi_resource.function_storage
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.Storage/storageAccounts/llamaproxyteststorage"
  }
}

override_resource {
  target = azapi_resource.function_app
  values = {
    output = { properties = { configuration = { ingress = { fqdn = "proxy.azurecontainerapps.io" } } } }
  }
}

run "ghcr_apps" {
  command = plan

  assert {
    condition     = azapi_resource.app.body.properties.template.containers[0].image == "ghcr.io/ggml-org/llama.cpp:server-cuda" && azapi_resource.app.body.properties.template.containers[0].env[0].name == "LLAMA_ARG_API_KEY"
    error_message = "llama.cpp must use its CUDA GHCR image and secure environment variable."
  }
  assert {
    condition     = azapi_resource.function_app.body.properties.template.containers[0].image == "ghcr.io/pogzyb/self-hosted-llamacpp/proxy:latest-azure" && azapi_resource.function_app.body.properties.template.containers[0].env[4].name == "LLAMACPP_API_KEY" && azapi_resource.function_app.body.properties.template.containers[0].env[5].name == "LLAMACPP_ENDPOINT"
    error_message = "The proxy must use its GHCR image and matching llama.cpp configuration."
  }
  assert {
    condition     = !contains(keys(azapi_resource.app.body.properties.configuration), "registries") && !contains(keys(azapi_resource.function_app.body.properties.configuration), "registries") && !azapi_resource.app.body.properties.configuration.ingress.external && azapi_resource.function_app.body.properties.configuration.ingress.external
    error_message = "Public GHCR images must not require registry credentials; only the proxy can be public."
  }
  assert {
    condition     = azapi_resource.app.body.properties.template.scale.minReplicas == 0 && azapi_resource.function_app.body.properties.template.scale.minReplicas == 0
    error_message = "The inference app and proxy must both scale to zero."
  }
}

run "reject_same_secret" {
  command = plan
  variables {
    proxy_api_key_secret_url = "https://example.vault.azure.net/secrets/llama-key"
  }
  expect_failures = [azapi_resource.function_app]
}
