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

- An Azure subscription, Azure CLI (signed in with `az login`), and Python 3
- Terraform 1.6 or newer
- A model uploaded to the root of the Azure Files share created by Terraform
- An A100-capable region and sufficient Container Apps managed environment GPU
  quota; see [Azure's GPU availability and quota guidance](https://learn.microsoft.com/azure/container-apps/gpu-serverless-overview)

The deploying identity needs permission to create resources and role
assignments. It also needs Key Vault data-plane permissions to list and create
secrets. On an RBAC-enabled vault, `Key Vault Secrets Officer` provides these
permissions; a vault's creator does not automatically receive them.

Run the interactive setup from the repository root:

```sh
az account set --subscription "<subscription>"
python3 prereqs/azure/setup_environment.py
```

The script prompts for the resource group, region, environment, vault and
secret names. It reuses existing resources and does not overwrite existing
secrets; it prompts for values only for missing secrets. Ensure reused keys
have different values. An existing environment must have a Consumption
workload profile. Newly created vault names must be globally unique.

If Key Vault returns an RBAC authorization error, the script offers to assign
`Key Vault Secrets Officer` to the signed-in identity at vault scope and waits
up to two minutes for propagation. This requires permission to create role
assignments. Alternatively, decline and ask an administrator to grant access
before rerunning. Other errors, including access-policy and firewall errors,
must be resolved separately. Existing vaults keep their current access model;
for an access-policy vault, grant the app identities secret `get` access
instead of the RBAC assignments shown below.

The script prints Terraform variable values, not keys. New keys are entered
without terminal echo and temporarily stored in private files for Azure CLI.
If setup fails, resources already created remain in Azure and can be reused
when rerunning it. The script does not request GPU quota or upload the model.

### Deploy

From [`terraform/azure`](terraform/azure), create a local variables file:

```hcl
model_filename                   = "model.gguf"
resource_group_name              = "rg-selfhostedllamacpp"
container_app_environment_name   = "selfhostedllamacpp"
llamacpp_api_key_secret_url      = "https://vault.vault.azure.net/secrets/llamacpp-api-key"
proxy_api_key_secret_url         = "https://vault.vault.azure.net/secrets/proxy-api-key"
storage_account_name_models      = "uniquemodelstorage"
storage_account_name_proxy       = "uniqueproxystorage"
proxy_image                      = "ghcr.io/pogzyb/self-hosted-llamacpp/proxy:v1.0.0-azure"
```

Use the values printed by the setup script for the group, environment and
secret URLs. Both storage account names must be globally unique.

Create the managed identities first, then grant the server identity access to
the backend secret and the proxy identity access to both secrets. Replace the
vault and secret names below with the names used during setup:

```sh
terraform init
terraform apply -target=azurerm_user_assigned_identity.server -target=azurerm_user_assigned_identity.proxy
VAULT_ID=$(az keyvault show --name "<vault-name>" --query id -o tsv)
SERVER_ID=$(terraform output -raw identity_principal_id)
PROXY_ID=$(terraform output -raw function_identity_principal_id)
az role assignment create --assignee-object-id "$SERVER_ID" --assignee-principal-type ServicePrincipal \
  --role "Key Vault Secrets User" --scope "$VAULT_ID/secrets/<llamacpp-secret-name>"
az role assignment create --assignee-object-id "$PROXY_ID" --assignee-principal-type ServicePrincipal \
  --role "Key Vault Secrets User" --scope "$VAULT_ID/secrets/<llamacpp-secret-name>"
az role assignment create --assignee-object-id "$PROXY_ID" --assignee-principal-type ServicePrincipal \
  --role "Key Vault Secrets User" --scope "$VAULT_ID/secrets/<proxy-secret-name>"
```

After role assignments propagate, apply the full deployment:

```sh
terraform apply
```

The backend Container App remains internal to the Container Apps environment.
Send inference requests to the public `function_hostname` output and include
the proxy secret in the `X-API-KEY` header. The proxy health endpoint,
`/healthz`, does not require a key.

## Proxy development

Run the Python tests from the Azure proxy directory:

```sh
cd proxy/azure
pip install -r requirements.txt
python -m unittest
```

The proxy validates configuration at startup and expects `API_KEY`,
`LLAMACPP_API_KEY`, and `LLAMACPP_ENDPOINT`. `LLAMACPP_ENDPOINT` must be an
origin URL and uses HTTPS except for a loopback development server.

