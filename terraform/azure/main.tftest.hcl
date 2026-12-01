mock_provider "azurerm" {}
mock_provider "azapi" {}

variables {
  model_filename              = "model.gguf"
  llamacpp_api_key_secret_url = "https://example.vault.azure.net/secrets/llama-key"
  proxy_api_key_secret_url    = "https://example.vault.azure.net/secrets/proxy-key"
  storage_account_name_proxy  = "llamaproxyteststorage"
}

override_data {
  target = data.azurerm_resource_group.existing
  values = {
    id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test"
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

override_data {
  target = data.azapi_resource.environment_updated
  values = {
    output = { identity = { principalId = "00000000-0000-0000-0000-000000000001" } }
  }
}

override_data {
  target = data.azurerm_resources.vault
  values = {
    resources = [{
      id                  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vault-rg/providers/Microsoft.KeyVault/vaults/example"
      name                = "example"
      resource_group_name = "vault-rg"
      location            = "westus3"
      type                = "Microsoft.KeyVault/vaults"
      tags                = {}
    }]
  }
}

override_data {
  target = data.azurerm_key_vault.vault
  values = {
    id                         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vault-rg/providers/Microsoft.KeyVault/vaults/example"
    vault_uri                  = "https://example.vault.azure.net/"
    tenant_id                  = "00000000-0000-0000-0000-000000000005"
    rbac_authorization_enabled = true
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
  target = azapi_resource.storage_account
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.Storage/storageAccounts/llamamodelstorage"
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
    condition     = azapi_resource_action.environment.method == "PATCH" && azapi_resource_action.environment.body.location == "westus3" && !contains(keys(azapi_resource_action.environment.body.properties), "appLogsConfiguration")
    error_message = "The existing environment must be patched without replacing its logging configuration."
  }
  assert {
    condition     = length(azapi_resource_action.environment.body.properties.workloadProfiles) == 2 && azapi_resource_action.environment.body.properties.workloadProfiles[0].name == "Consumption" && azapi_resource_action.environment.body.properties.workloadProfiles[1].name == "gpu-a100" && azapi_resource_action.environment.body.identity.type == "SystemAssigned"
    error_message = "The patch must preserve existing profiles and add the GPU profile and system identity."
  }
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
  assert {
    condition = (
      length(azurerm_role_assignment.secret_access) == 3 &&
      azurerm_role_assignment.secret_access["server_llamacpp"].principal_id == azurerm_user_assigned_identity.server.principal_id &&
      azurerm_role_assignment.secret_access["proxy_llamacpp"].principal_id == azurerm_user_assigned_identity.proxy.principal_id &&
      azurerm_role_assignment.secret_access["proxy_client"].principal_id == azurerm_user_assigned_identity.proxy.principal_id &&
      endswith(azurerm_role_assignment.secret_access["server_llamacpp"].scope, "/vaults/example/secrets/llama-key") &&
      endswith(azurerm_role_assignment.secret_access["proxy_llamacpp"].scope, "/vaults/example/secrets/llama-key") &&
      endswith(azurerm_role_assignment.secret_access["proxy_client"].scope, "/vaults/example/secrets/proxy-key") &&
      alltrue([for assignment in azurerm_role_assignment.secret_access : assignment.role_definition_name == "Key Vault Secrets User"]) &&
      length(azurerm_key_vault_access_policy.secret_access) == 0
    )
    error_message = "RBAC grants must give each identity access to its required secrets only."
  }
}

run "identity_after_patch" {
  command = apply

  assert {
    condition     = azurerm_role_assignment.storage_access.principal_id == data.azapi_resource.environment_updated.output.identity.principalId
    error_message = "The storage role assignment must use the identity read after the patch."
  }
}

run "preserve_existing_environment_settings" {
  command = plan

  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.App/managedEnvironments/test"
      location = "westus3"
      output = {
        identity = {
          userAssignedIdentities = {
            "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/existing" = {}
          }
        }
        properties = {
          workloadProfiles = [
            { name = "Consumption", workloadProfileType = "Consumption" },
            { name = "gpu-a100", workloadProfileType = "Consumption-GPU-NC24-A100" }
          ]
        }
      }
    }
  }

  assert {
    condition     = length(azapi_resource_action.environment.body.properties.workloadProfiles) == 2 && azapi_resource_action.environment.body.identity.type == "SystemAssigned, UserAssigned" && length(keys(azapi_resource_action.environment.body.identity.userAssignedIdentities)) == 1
    error_message = "The patch must retain existing user-assigned identities and avoid duplicating the GPU profile."
  }
}

run "preserve_workload_profile_value_types" {
  command = plan

  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.App/managedEnvironments/test"
      location = "westus3"
      output = {
        properties = {
          workloadProfiles = [
            { name = "Consumption", workloadProfileType = "Consumption", enableFips = false },
            { name = "dedicated", workloadProfileType = "D4", enableFips = true, minimumCount = 1, maximumCount = 3 },
          ]
        }
      }
    }
  }

  assert {
    condition = jsonencode(azapi_resource_action.environment.body.properties.workloadProfiles) == jsonencode([
      { name = "Consumption", workloadProfileType = "Consumption", enableFips = false },
      { name = "dedicated", workloadProfileType = "D4", enableFips = true, minimumCount = 1, maximumCount = 3 },
      { name = "gpu-a100", workloadProfileType = "Consumption-GPU-NC24-A100" },
    ])
    error_message = "Existing boolean and numeric workload profile fields must retain their JSON types."
  }
}

run "reject_missing_workload_profiles" {
  command = plan

  override_data {
    target = data.azapi_resource.environment
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.App/managedEnvironments/test"
      location = "westus3"
      output   = { properties = { workloadProfiles = null } }
    }
  }

  expect_failures = [azapi_resource_action.environment]
}

run "reject_same_secret" {
  command = plan
  variables {
    proxy_api_key_secret_url = "https://example.vault.azure.net/secrets/llama-key"
  }
  expect_failures = [azapi_resource.function_app]
}

run "reject_same_secret_different_version" {
  command = plan
  variables {
    proxy_api_key_secret_url = "https://example.vault.azure.net/secrets/LLAMA-key/123456"
  }
  expect_failures = [azapi_resource.function_app]
}

run "legacy_vault_access" {
  command = plan
  override_data {
    target = data.azurerm_key_vault.vault
    values = {
      id                         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vault-rg/providers/Microsoft.KeyVault/vaults/example"
      vault_uri                  = "https://example.vault.azure.net/"
      tenant_id                  = "00000000-0000-0000-0000-000000000005"
      rbac_authorization_enabled = false
    }

  }
  assert {
    condition = (
      length(azurerm_role_assignment.secret_access) == 0 &&
      length(azurerm_key_vault_access_policy.secret_access) == 2 &&
      azurerm_key_vault_access_policy.secret_access["server"].object_id == azurerm_user_assigned_identity.server.principal_id &&
      azurerm_key_vault_access_policy.secret_access["proxy-example"].object_id == azurerm_user_assigned_identity.proxy.principal_id &&
      toset(azurerm_key_vault_access_policy.secret_access["proxy-example"].secret_permissions) == toset(["Get"])
    )
    error_message = "Legacy vaults must receive one Get-only access policy per identity."
  }
}

run "reject_unmatched_vault" {
  command = plan

  override_data {
    target = data.azurerm_resources.vault
    values = { resources = [] }
  }

  expect_failures = [data.azurerm_key_vault.vault]
}

run "reject_mismatched_vault_uri" {
  command = plan

  override_data {
    target = data.azurerm_key_vault.vault
    values = {
      id                         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vault-rg/providers/Microsoft.KeyVault/vaults/example"
      vault_uri                  = "https://example.vault.usgovcloudapi.net/"
      tenant_id                  = "00000000-0000-0000-0000-000000000005"
      rbac_authorization_enabled = true
    }
  }

  expect_failures = [data.azurerm_key_vault.vault]
}
