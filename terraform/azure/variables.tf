variable "resource_group_name" {
  type    = string
  default = "rg-selfhostedllamacpp"
}

variable "project_prefix" {
  type        = string
  description = "Project prefix used for resource naming."
  default     = "selfhostedllamacpp"
}

variable "container_app_environment_name" {
  type    = string
  default = "selfhostedllamacpp"
}

variable "llamacpp_image" {
  type        = string
  description = "Public GHCR image for the CUDA-enabled llama.cpp server."
  default     = "ghcr.io/ggml-org/llama.cpp:server-cuda"
}

variable "proxy_image" {
  type        = string
  description = "Public GHCR image containing the API-key proxy."
  default     = "ghcr.io/pogzyb/self-hosted-llamacpp/proxy:latest-azure"
}

variable "storage_account_name_models" {
  type    = string
  default = "selfhostedllamacppmodels"
  description = "Name of the storage account for the GGUF models used by the llama.cpp server."
}

variable "storage_account_name_proxy" {
  type    = string
  default = "selfhostedllamacppproxy"
  description = "Name of the storage account for the proxy function app."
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

variable "proxy_api_key_secret_url" {
  type        = string
  description = "HTTPS Key Vault secret URI for the proxy client key (different from the backend key)."

  validation {
    condition     = can(regex("^https://[a-zA-Z0-9.-]+/secrets/[a-zA-Z0-9-]+(/[a-zA-Z0-9]+)?$", var.proxy_api_key_secret_url))
    error_message = "proxy_api_key_secret_url must be an HTTPS Key Vault secret URI."
  }
}
