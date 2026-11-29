output "hostname" {
  description = "Internal llama.cpp container app HTTPS hostname."
  value       = azapi_resource.app.output.properties.configuration.ingress.fqdn
}

output "identity_principal_id" {
  description = "Principal ID to grant access to the Key Vault secret."
  value       = azurerm_user_assigned_identity.registry.principal_id
}

output "function_hostname" {
  description = "Function proxy container app HTTPS hostname."
  value       = azapi_resource.function_app.output.properties.configuration.ingress.fqdn
}

output "function_identity_principal_id" {
  description = "Principal ID to grant access to both Key Vault secrets."
  value       = azurerm_user_assigned_identity.proxy.principal_id
}
