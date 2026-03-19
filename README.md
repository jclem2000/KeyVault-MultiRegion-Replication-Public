# Low Cost, Asynchronous Multi-Region Secret Replication for Azure Key Vault

## Overview

This Terraform deployment implements low-cost, asynchronous, bi-directional secret replication between two Azure Key Vaults:

- Primary region: South Central US
- Secondary region: Sweden Central

The architecture uses:

- Key Vault Event Grid system topics
- Direct Event Grid delivery to Azure Functions (no Service Bus)
- Managed identity + RBAC for all data-plane access
- Public endpoints for Key Vault, Function App, and Storage

> [!IMPORTANT]
> This sample is optimized for low cost and deployment simplicity. For production environments, use private networking (for example, Private Endpoints), enable purge protection, and apply your organization's security baseline.
>
> A private endpoint-based architecture sample is available here: [Private Key Vault Multi-Region Replication](https://github.com/joclemen_microsoft/KeyVault-MultiRegion).

RBAC-first authentication posture:

- No storage account keys are used by Function Apps.
- Storage shared key access is explicitly disabled (`shared_access_key_enabled = false`).
- Key Vault authorization is RBAC-based (`rbac_authorization_enabled = true`).

## Prerequisites

- Azure subscription with permission to create resource groups, Key Vault, Storage, Function App, Event Grid, and RBAC assignments
- Azure subscription with permission for data plan operations on Key Vault secrets (for verification testing) and Storage (for function package deployment)
- Terraform >= 1.0
- Azure CLI authenticated
- Terraform AzureRM provider ~> 4.0

## Deployment Architecture

![Architecture diagram](./images/keyvault-multiregion.png)

## Deployed Resources

Per region, Terraform deploys:

- Resource group
- Key Vault (Standard SKU)
- Event Grid system topic for Key Vault events
- Linux Function App on Consumption (Y1)
- Storage account (Standard_LRS)
  
### Storage accounts

Four storage services are used, each with a distinct purpose:

| Storage Service | Why It's Needed |
| --- | --- |
| Blob | `WEBSITE_RUN_FROM_PACKAGE` — function code zip is read from a blob container (`deployments/functionapp.zip`) via managed identity |
| File (SMB Share) | Azure Functions runtime uses a file share (`AzureWebJobsStorage` content share) for internal host coordination files |
| Queue | Azure Functions runtime uses queues internally for trigger and poison message handling |
| Table | Azure Functions runtime uses tables for distributed lock management and instance tracking |

All four are required on both storage accounts (`salcmrkvprimaryfunc` and `salcmrkvsecondaryfunc`). Blob is the only one that's explicitly app-configured; the other three are consumed transparently by the Functions host via AzureWebJobsStorage.

## Full Resource Inventory

The following resources are defined in Terraform.

### Azure resources

| Type | Primary | Secondary |
| --- | --- | --- |
| Resource Group | `rg-lcmrkv-primary` | `rg-lcmrkv-secondary` |
| Key Vault | `kv-lcmrkv-primary` | `kv-lcmrkv-secondary` |
| Event Grid System Topic | `evgt-kv-lcmrkv-primary` | `evgt-kv-lcmrkv-secondary` |
| Event Grid Subscription | `kv-to-function-primary` | `kv-to-function-secondary` |
| Storage Account | `salcmrkvprimaryfunc` | `salcmrkvsecondaryfunc` |
| App Service Plan | `asp-lcmrkv-primary` | `asp-lcmrkv-secondary` |
| Linux Function App | `func-lcmrkv-primary` | `func-lcmrkv-secondary` |

### RBAC assignments

| Scope | Primary Function Identity | Secondary Function Identity | Event Grid Identity |
| --- | --- | --- | --- |
| Primary Key Vault | Key Vault Secrets Officer | Key Vault Secrets Officer | Key Vault Reader |
| Secondary Key Vault | Key Vault Secrets Officer | Key Vault Secrets Officer | Key Vault Reader |
| Primary Storage Account | Storage Blob Data Contributor, Storage File Data SMB Share Contributor, Storage Queue Data Contributor, Storage Table Data Contributor | - | - |
| Secondary Storage Account | - | Storage Blob Data Contributor, Storage File Data SMB Share Contributor, Storage Queue Data Contributor, Storage Table Data Contributor | - |

### Identities and roles

| Identity | Azure resource | Roles assigned |
| --- | --- | --- |
| Primary Function managed identity (`azurerm_linux_function_app.primary.identity`) | Primary Key Vault | Key Vault Secrets Officer |
| Primary Function managed identity (`azurerm_linux_function_app.primary.identity`) | Secondary Key Vault | Key Vault Secrets Officer |
| Primary Function managed identity (`azurerm_linux_function_app.primary.identity`) | Primary Storage Account | Storage Blob Data Contributor, Storage File Data SMB Share Contributor, Storage Queue Data Contributor, Storage Table Data Contributor |
| Secondary Function managed identity (`azurerm_linux_function_app.secondary.identity`) | Primary Key Vault | Key Vault Secrets Officer |
| Secondary Function managed identity (`azurerm_linux_function_app.secondary.identity`) | Secondary Key Vault | Key Vault Secrets Officer |
| Secondary Function managed identity (`azurerm_linux_function_app.secondary.identity`) | Secondary Storage Account | Storage Blob Data Contributor, Storage File Data SMB Share Contributor, Storage Queue Data Contributor, Storage Table Data Contributor |
| Primary Event Grid system topic managed identity (`azurerm_eventgrid_system_topic.kv_primary.identity`) | Primary Key Vault | Key Vault Reader |
| Secondary Event Grid system topic managed identity (`azurerm_eventgrid_system_topic.kv_secondary.identity`) | Secondary Key Vault | Key Vault Reader |

### Terraform helper resources

- `null_resource.func_primary_share`
- `null_resource.func_secondary_share`

Function apps are configured with:

- PRIMARY_KEY_VAULT_URI / SECONDARY_KEY_VAULT_URI
- PRIMARY_KEY_VAULT_NAME / SECONDARY_KEY_VAULT_NAME
- AzureWebJobsStorage using managed identity

## Event Flow

1. A secret is created or updated in a Key Vault.
2. The regional Event Grid system topic emits an event.
3. Event Grid delivers the event directly to the regional Function endpoint.
4. The Function reads the secret version from the source vault.
5. The Function writes the secret into the opposite vault.

Supported event types:

- Microsoft.KeyVault.SecretNewVersionCreated (replicated)
- Microsoft.KeyVault.SecretNearExpiry (logged)
- Microsoft.KeyVault.SecretExpired (logged)

## Deployment Instructions

For first-time deployment, follow a two-phase Terraform sequence around function code deployment. Event Grid validates the Azure Function endpoint during subscription creation. If subscriptions are created before function code is deployed and triggers are synced, endpoint validation can fail and subscriptions may not be created reliably.

### Initial Terraform Deployment

Provision core infrastructure first, with Event Grid subscriptions intentionally disabled:

```powershell
terraform init
terraform plan -out=tfplan -var="enable_eventgrid_function_subscriptions=false"
terraform apply tfplan
```

If first-pass deployment shows transient Azure control-plane errors such as `HTTP response was nil; connection may have been reset`, use the following recovery flow:

```powershell
# Refresh provider/plugins and rerun with lower parallelism to reduce ARM API burst failures
terraform init -upgrade
terraform apply -var="enable_eventgrid_function_subscriptions=false" -parallelism=2
```

If the same transient errors persist, rerun apply once more after a short wait:

```powershell
Start-Sleep -Seconds 20
terraform apply -var="enable_eventgrid_function_subscriptions=false" -parallelism=2
```

> [!NOTE]
> This sample creates many role assignments immediately after managed identities are provisioned. Transient ARM networking resets and identity propagation delays can still happen during the first pass and are usually resolved by retrying apply.

### Deploy Function Code

Linux Consumption (`Y1`) supports package deployment from a **URL** (`WEBSITE_RUN_FROM_PACKAGE=<URL>`). This repo is configured to use private blob URLs and managed identity.

Deployment steps:

1. Build dependencies into the package payload (required for external package URL deployments).

> [!NOTE]
> Runtime/package version rule: the Python version used to build `.python_packages` must match the Function App runtime minor version. This repo is configured for Python `3.12`.

Run this command in WSL:

```bash
# Preferred (Python launcher)
python3 -m pip install --upgrade pip
python3 -m pip install -r requirements.txt --target .python_packages/lib/site-packages
```

Run these commands in PowerShell:

1. Create `functionapp.zip`.

```powershell
Compress-Archive -Path host.json,requirements.txt,replicatefunc,.python_packages -DestinationPath functionapp.zip -Force
```

1. Create private deployment containers (one-time).

```powershell
az storage container create --account-name salcmrkvprimaryfunc --name deployments --auth-mode login --public-access off
az storage container create --account-name salcmrkvsecondaryfunc --name deployments --auth-mode login --public-access off
```

1. Upload package to both deployment blobs.

```powershell
az storage blob upload --account-name salcmrkvprimaryfunc --container-name deployments --name functionapp.zip --file functionapp.zip --overwrite --auth-mode login
az storage blob upload --account-name salcmrkvsecondaryfunc --container-name deployments --name functionapp.zip --file functionapp.zip --overwrite --auth-mode login
```

1. Restart both apps so they remount the updated package URL.

```powershell
az functionapp restart --resource-group rg-lcmrkv-primary --name func-lcmrkv-primary
az functionapp restart --resource-group rg-lcmrkv-secondary --name func-lcmrkv-secondary
```

1. Sync triggers.

```powershell
$subscriptionId = az account show --query id --output tsv

az rest --method post --url "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/rg-lcmrkv-primary/providers/Microsoft.Web/sites/func-lcmrkv-primary/syncfunctiontriggers?api-version=2016-08-01" --body "{}"
az rest --method post --url "https://management.azure.com/subscriptions/$subscriptionId/resourceGroups/rg-lcmrkv-secondary/providers/Microsoft.Web/sites/func-lcmrkv-secondary/syncfunctiontriggers?api-version=2016-08-01" --body "{}"
```

If you get Bad Request here, verify each app exists and is Running, then retry:

```powershell
az functionapp show --resource-group rg-lcmrkv-primary --name func-lcmrkv-primary --query "{state:state, host:defaultHostName}" -o table
az functionapp show --resource-group rg-lcmrkv-secondary --name func-lcmrkv-secondary --query "{state:state, host:defaultHostName}" -o table
```

### Final Terraform Deployment

After code is deployed and triggers are synced, enable/create the Event Grid subscriptions:

```powershell
terraform plan -out=tfplan -var="enable_eventgrid_function_subscriptions=true"
terraform apply tfplan
```

After initial setup is complete, routine runs can use standard `terraform apply` commands since `enable_eventgrid_function_subscriptions` defaults to `true`.

Current package URLs configured in Terraform:

```text
https://salcmrkvprimaryfunc.blob.core.windows.net/deployments/functionapp.zip
https://salcmrkvsecondaryfunc.blob.core.windows.net/deployments/functionapp.zip
```

Managed identity access requirements for this flow:

- Function app identity must have `Storage Blob Data Reader` on the package blob/container/account.
- This repo currently grants `Storage Blob Data Contributor` on each function storage account, which includes read access.
- For Python apps using external package URL, dependencies must be included inside the ZIP (`.python_packages/lib/site-packages`). Remote build is not performed in this deployment model.

## LCMRKV Workload Verification

Grant your user temporary Key Vault secret permissions for testing:

```powershell
$userObjectId = az ad signed-in-user show --query id --output tsv
$primaryKvId = az keyvault show --name kv-lcmrkv-primary --resource-group rg-lcmrkv-primary --query id --output tsv
$secondaryKvId = az keyvault show --name kv-lcmrkv-secondary --resource-group rg-lcmrkv-secondary --query id --output tsv

az role assignment create --role "Key Vault Secrets Officer" --assignee "$userObjectId" --scope "$primaryKvId"
az role assignment create --role "Key Vault Secrets Officer" --assignee "$userObjectId" --scope "$secondaryKvId"
```

### Security Policy deployment drift

Some tenants have policies to "deploy if not found" to change public network access settings on Key Vaults and Storage Accounts. If your Verification test fails, you may see this error and need to update these settings.

```bash
(Forbidden) Public network access is disabled and request is not from a trusted service nor via an approved private link.
```

> [!NOTE]
> Some organizations apply policy-driven network settings automatically. If access tests fail after deployment, review and reconcile policy effects before retesting.

Two resource types must be updated to re-enable public access: Key Vaults and storage accounts. If your tenant policies restrict public network access, run the following commands to re-enable public network access on the deployed resources:

```powershell
# Key Vault
az keyvault update --name kv-lcmrkv-primary --resource-group rg-lcmrkv-primary --public-network-access Enabled
az keyvault update --name kv-lcmrkv-secondary --resource-group rg-lcmrkv-secondary --public-network-access Enabled
# Storage Account
az storage account update --name salcmrkvprimaryfunc --resource-group rg-lcmrkv-primary --public-network-access Enabled
az storage account update --name salcmrkvsecondaryfunc --resource-group rg-lcmrkv-secondary --public-network-access Enabled
```

> [!IMPORTANT]
> Please wait at least 15 minutes after running these commands before testing access to secrets, as it can take some time for the changes to propagate and for your user permissions to be updated.

### Replication testing

Primary to secondary test (PowerShell):

```powershell
$testName = "test-p2s"
$expectedValue = "updated-value-$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"

az keyvault secret set --vault-name kv-lcmrkv-primary --name $testName --value $expectedValue
Start-Sleep -Seconds 20
az keyvault secret show --vault-name kv-lcmrkv-primary --name $testName --query value --output tsv
az keyvault secret show --vault-name kv-lcmrkv-secondary --name $testName --query value --output tsv
```

Secondary to primary test (PowerShell):

```powershell
$testName = "test-s2p"
$expectedValue = "updated-value-$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"

az keyvault secret set --vault-name kv-lcmrkv-secondary --name $testName --value $expectedValue
Start-Sleep -Seconds 20
az keyvault secret show --vault-name kv-lcmrkv-secondary --name $testName --query value --output tsv
az keyvault secret show --vault-name kv-lcmrkv-primary --name $testName --query value --output tsv
```

## Operational Notes

- Functions are triggered by Event Grid (see `replicatefunc/function.json`).
- Public endpoints are enabled to minimize deployment complexity and cost.
- `enable_eventgrid_function_subscriptions` defaults to `true`; use `-var="enable_eventgrid_function_subscriptions=false"` for the initial Terraform pass before function code deployment.
- Purge protection is currently disabled for faster iteration; enable it before production.

## Cost Notes

### Resources per Region

Each region deploys identically:

- 1× Key Vault (Standard)
- 1× Storage Account (Standard LRS)
- 1× App Service Plan (Y1)
- 1× Function App (Linux, Python 3.12)
- 1× Event Grid System Topic
- 1× Event Grid Subscription

### Estimated Monthly Costs (USD)

Estimates assume low-volume Key Vault replication (< 10,000 secret operations/month). Primary region is South Central US; secondary is Sweden Central — pricing is comparable between regions.

| Service | SKU / Tier | Billing Model | Est. $/month (per region) |
| ------- | ---------- | ------------- | ------------------------ |
| Key Vault | Standard | $0.03 per 10,000 ops | ~$0.00 |
| Storage Account – Blob | Standard LRS hot | $0.0184/GB/month | ~$0.01 |
| Storage Account – Files | Standard LRS hot | $0.0600/GB/month | ~$0.01 |
| Storage Account – Queue/Table | Standard LRS | $0.0004 per 10,000 transactions | ~$0.00 |
| App Service Plan (Y1) | Consumption | No idle charge | $0.00 |
| Function App – executions | Consumption | First 1M exec + 400,000 GB-s free¹ | ~$0.00 |
| Event Grid System Topic | System topic | First 100,000 ops/month free | ~$0.00 |
| **Per-region subtotal** | | | **~$0.02** |

| | |
| --- | --- |
| Primary region (South Central US) | ~$0.02/month |
| Secondary region (Sweden Central) | ~$0.02/month |
| **Total (both regions)** | **~$0.04/month** |

¹ The 1M execution and 400,000 GB-s free grants are per-subscription per-month and are shared across both function apps.

> [!NOTE]
> Prices are approximate based on Azure public pricing as of early 2026. Actual costs scale with Key Vault operation volume. At 100,000 ops/month per vault the Key Vault line increases to ~$0.30/region. Use the Azure Pricing Calculator for precise region-specific estimates.

## Cleanup

Destroy all deployed resources:

```bash
terraform destroy -auto-approve
```
