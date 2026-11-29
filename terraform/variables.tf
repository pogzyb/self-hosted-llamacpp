variable "resource_group_name" {
  type    = string
  default = "rg-acagpus"
}

variable "environment_name" {
  type    = string
  default = "acagpus"
}

variable "registry_name" {
  type    = string
  default = "images"
}

variable "registry_resource_group_name" {
  type        = string
  description = "Resource group containing the existing container registry."
}

variable "storage_account_name" {
  type    = string
  default = "acagpusmodelstorage"
}

variable "model_filename" {
  type        = string
  description = "GGUF filename at the root of the Azure Files share."

  validation {
    condition     = can(regex("^[^/[:cntrl:]]+\\.gguf$", var.model_filename))
    error_message = "model_filename must be a GGUF filename without slashes or control characters."
  }
}

variable "llamacpp_api_key_secret_url" {
  type        = string
  description = "HTTPS Key Vault secret URI for the llama.cpp API key."

  validation {
    condition     = can(regex("^https://[a-zA-Z0-9.-]+/secrets/[a-zA-Z0-9-]+(/[a-zA-Z0-9]+)?$", var.llamacpp_api_key_secret_url))
    error_message = "llamacpp_api_key_secret_url must be an HTTPS Key Vault secret URI."
  }
}

variable "function_app_name" {
  type        = string
  description = "Name of the function proxy Container App."

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,30}[a-z0-9]$", var.function_app_name)) && !strcontains(var.function_app_name, "--")
    error_message = "function_app_name must be 2-32 lowercase letters, digits or hyphens, starting with a letter, ending with a letter or digit, and without consecutive hyphens."
  }
}

variable "function_storage_account_name" {
  type        = string
  description = "Globally unique storage account name for the Function App."

  validation {
    condition     = can(regex("^[a-z0-9]{3,24}$", var.function_storage_account_name))
    error_message = "function_storage_account_name must contain 3-24 lowercase letters or digits."
  }
}

variable "proxy_api_key_secret_url" {
  type        = string
  description = "HTTPS Key Vault secret URI for the proxy client key (different from the backend key)."

  validation {
    condition     = can(regex("^https://[a-zA-Z0-9.-]+/secrets/[a-zA-Z0-9-]+(/[a-zA-Z0-9]+)?$", var.proxy_api_key_secret_url))
    error_message = "proxy_api_key_secret_url must be an HTTPS Key Vault secret URI."
  }
}
