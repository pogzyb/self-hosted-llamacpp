locals {
  secret_urls = {
    llamacpp = var.llamacpp_api_key_secret_url
    proxy    = var.proxy_api_key_secret_url
  }
  secret_vaults = {
    for key, url in local.secret_urls : key => lower(split(".", split("/", url)[2])[0])
  }
  secret_names = {
    for key, url in local.secret_urls : key => split("/", url)[4]
  }
}

data "azurerm_resources" "vault" {
  for_each = toset(values(local.secret_vaults))
  name     = each.key
  type     = "Microsoft.KeyVault/vaults"
}

data "azurerm_key_vault" "vault" {
  for_each = toset(values(local.secret_vaults))
  name     = each.key
  resource_group_name = try(one([
    for vault in data.azurerm_resources.vault[each.key].resources : vault.resource_group_name
    if lower(vault.name) == each.key
  ]), null)

  lifecycle {
    precondition {
      condition = length([
        for vault in data.azurerm_resources.vault[each.key].resources : vault
        if lower(vault.name) == each.key
      ]) == 1
      error_message = "Each secret URL must reference an accessible Key Vault in the configured Azure subscription."
    }
    postcondition {
      condition = alltrue([
        for key, url in local.secret_urls :
        lower(split("/", url)[2]) == lower(trimsuffix(trimprefix(self.vault_uri, "https://"), "/"))
        if local.secret_vaults[key] == each.key
      ])
      error_message = "Each secret URL must use the matching Key Vault's Azure vault URI."
    }
  }
}

locals {
  secret_access = {
    server_llamacpp = {
      vault     = local.secret_vaults.llamacpp
      secret    = local.secret_names.llamacpp
      principal = azurerm_user_assigned_identity.server.principal_id
    }
    proxy_llamacpp = {
      vault     = local.secret_vaults.llamacpp
      secret    = local.secret_names.llamacpp
      principal = azurerm_user_assigned_identity.proxy.principal_id
    }
    proxy_client = {
      vault     = local.secret_vaults.proxy
      secret    = local.secret_names.proxy
      principal = azurerm_user_assigned_identity.proxy.principal_id
    }
  }
  legacy_vault_access = merge(
    {
      server = {
        vault     = local.secret_vaults.llamacpp
        principal = azurerm_user_assigned_identity.server.principal_id
      }
    },
    {
      for vault in toset(values(local.secret_vaults)) : "proxy-${vault}" => {
        vault     = vault
        principal = azurerm_user_assigned_identity.proxy.principal_id
      }
    }
  )
}

resource "azurerm_role_assignment" "secret_access" {
  for_each = {
    for name, access in local.secret_access : name => access
    if data.azurerm_key_vault.vault[access.vault].rbac_authorization_enabled
  }

  scope                            = "${data.azurerm_key_vault.vault[each.value.vault].id}/secrets/${each.value.secret}"
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = each.value.principal
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azurerm_key_vault_access_policy" "secret_access" {
  for_each = {
    for name, access in local.legacy_vault_access : name => access
    if !data.azurerm_key_vault.vault[access.vault].rbac_authorization_enabled
  }

  key_vault_id       = data.azurerm_key_vault.vault[each.value.vault].id
  tenant_id          = data.azurerm_key_vault.vault[each.value.vault].tenant_id
  object_id          = each.value.principal
  secret_permissions = ["Get"]
}
