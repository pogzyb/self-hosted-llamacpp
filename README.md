# self-hosted-llamacpp

Run a llama.cpp model on Azure Container Apps serverless GPU infrastructure.

The public-facing proxy is a lightweight Azure Functions Container App. It checks
`X-API-KEY` before forwarding a request and runs without waking the internal
llama.cpp app when authentication fails. Both apps can scale to zero.

## Images

- The inference app uses `ghcr.io/ggml-org/llama.cpp:server-cuda`.
- Releases of this repository publish the proxy from
  [`proxy/azure/Dockerfile`](proxy/azure/Dockerfile) to
  `ghcr.io/pogzyb/self-hosted-llamacpp/proxy`.

After the first proxy release, make the GHCR package public. Container Apps
pulls both public images anonymously; no Azure Container Registry is required.
Pin `llamacpp_image` and `proxy_image` to release tags for repeatable
deployments.

## Azure deployment

### Prerequisites

- An Azure subscription and an existing Container Apps environment in a
  workload-profile subscription
- Terraform 1.6 or newer
- A model uploaded to the root of the Azure Files share created by Terraform
- Two different Key Vault secrets: one client key for the proxy and one key for
  llama.cpp

The deploying identity needs permission to create the resources and role
assignments. The server and proxy identities need `Key Vault Secrets User` on
their respective Key Vault secrets after Terraform reports their principal
IDs.

### Deploy

From [`terraform/azure`](terraform/azure), create a local variables file:

```hcl
model_filename                   = "model.gguf"
llamacpp_api_key_secret_url      = "https://vault.vault.azure.net/secrets/llamacpp-api-key"
proxy_api_key_secret_url         = "https://vault.vault.azure.net/secrets/proxy-api-key"
function_storage_account_name    = "globallyuniquestorage"
proxy_image                      = "ghcr.io/pogzyb/self-hosted-llamacpp/proxy:v1.0.0-azure"
```

Then initialize and apply:

```sh
terraform init
terraform apply
```

The backend Container App remains internal to the Container Apps environment.
Send inference requests to the public `function_hostname` output and include
the proxy secret in the `X-API-KEY` header. The proxy health endpoint,
`/healthz`, does not require a key.

## Proxy development

Run the Go tests from the Azure proxy directory:

```sh
cd proxy/azure
go test ./...
```

The proxy validates configuration at startup and expects `API_KEY`,
`LLAMACPP_API_KEY`, and `LLAMACPP_ENDPOINT`. `LLAMACPP_ENDPOINT` must be an
origin URL and uses HTTPS except for a loopback development server.

