terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }
}

provider "azurerm" {
  features {}
  storage_use_azuread = true
}

variable "enable_eventgrid_function_subscriptions" {
  description = "Create Event Grid subscriptions to Function endpoints. Defaults to true so routine terraform apply does not remove subscriptions."
  type        = bool
  default     = true
}

# We need the tenant id for the key vault.
data "azurerm_client_config" "this" {}

resource "azurerm_resource_group" "primary" {
  name     = "rg-lcmrkv-primary"
  location = "southcentralus"
}

resource "azurerm_resource_group" "secondary" {
  name     = "rg-lcmrkv-secondary"
  location = "swedencentral"
}

resource "azurerm_key_vault" "primary" {
  name                            = "kv-lcmrkv-primary"
  location                        = azurerm_resource_group.primary.location
  resource_group_name             = azurerm_resource_group.primary.name
  tenant_id                       = data.azurerm_client_config.this.tenant_id
  sku_name                        = "standard"
  purge_protection_enabled        = false
  enabled_for_deployment          = true
  enabled_for_disk_encryption     = true
  enabled_for_template_deployment = true
  rbac_authorization_enabled      = true
  public_network_access_enabled   = true
}

resource "azurerm_key_vault" "secondary" {
  name                            = "kv-lcmrkv-secondary"
  location                        = azurerm_resource_group.secondary.location
  resource_group_name             = azurerm_resource_group.secondary.name
  tenant_id                       = data.azurerm_client_config.this.tenant_id
  sku_name                        = "standard"
  purge_protection_enabled        = false
  enabled_for_deployment          = true
  enabled_for_disk_encryption     = true
  enabled_for_template_deployment = true
  rbac_authorization_enabled      = true
  public_network_access_enabled   = true
}

# Event Grid System Topics for Key Vault events
resource "azurerm_eventgrid_system_topic" "kv_primary" {
  name                = "evgt-kv-lcmrkv-primary"
  resource_group_name = azurerm_resource_group.primary.name
  location            = azurerm_resource_group.primary.location
  source_resource_id  = azurerm_key_vault.primary.id
  topic_type          = "Microsoft.KeyVault.vaults"

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_eventgrid_system_topic" "kv_secondary" {
  name                = "evgt-kv-lcmrkv-secondary"
  resource_group_name = azurerm_resource_group.secondary.name
  location            = azurerm_resource_group.secondary.location
  source_resource_id  = azurerm_key_vault.secondary.id
  topic_type          = "Microsoft.KeyVault.vaults"

  identity {
    type = "SystemAssigned"
  }
}

# Event Grid Event Subscriptions - Route Key Vault events to Functions
resource "azurerm_eventgrid_system_topic_event_subscription" "kv_to_function_primary" {
  count               = var.enable_eventgrid_function_subscriptions ? 1 : 0
  name                = "kv-to-function-primary"
  system_topic        = azurerm_eventgrid_system_topic.kv_primary.name
  resource_group_name = azurerm_resource_group.primary.name

  azure_function_endpoint {
    function_id = "${azurerm_linux_function_app.primary.id}/functions/replicatefunc"
  }

  included_event_types = [
    "Microsoft.KeyVault.SecretNewVersionCreated",
    "Microsoft.KeyVault.SecretNearExpiry",
    "Microsoft.KeyVault.SecretExpired"
  ]

  depends_on = [
    azurerm_role_assignment.evgt_primary_kv_reader
  ]
}

resource "azurerm_eventgrid_system_topic_event_subscription" "kv_to_function_secondary" {
  count               = var.enable_eventgrid_function_subscriptions ? 1 : 0
  name                = "kv-to-function-secondary"
  system_topic        = azurerm_eventgrid_system_topic.kv_secondary.name
  resource_group_name = azurerm_resource_group.secondary.name

  azure_function_endpoint {
    function_id = "${azurerm_linux_function_app.secondary.id}/functions/replicatefunc"
  }

  included_event_types = [
    "Microsoft.KeyVault.SecretNewVersionCreated",
    "Microsoft.KeyVault.SecretNearExpiry",
    "Microsoft.KeyVault.SecretExpired"
  ]

  depends_on = [
    azurerm_role_assignment.evgt_secondary_kv_reader
  ]
}

resource "azurerm_storage_account" "primary_func" {
  name                          = "salcmrkvprimaryfunc"
  resource_group_name           = azurerm_resource_group.primary.name
  location                      = azurerm_resource_group.primary.location
  account_tier                  = "Standard"
  account_replication_type      = "LRS"
  public_network_access_enabled = true
  shared_access_key_enabled     = false
  # NOTE: shared_access_key_enabled is enforced to false by Azure Policy
  # File shares are created using ARM API (az storage share-rm) which doesn't require shared key access
}

resource "azurerm_service_plan" "primary" {
  name                = "asp-lcmrkv-primary"
  location            = azurerm_resource_group.primary.location
  resource_group_name = azurerm_resource_group.primary.name
  os_type             = "Linux"
  sku_name            = "Y1"
}

resource "azurerm_linux_function_app" "primary" {
  name                          = "func-lcmrkv-primary"
  location                      = azurerm_resource_group.primary.location
  resource_group_name           = azurerm_resource_group.primary.name
  service_plan_id               = azurerm_service_plan.primary.id
  storage_account_name          = azurerm_storage_account.primary_func.name
  storage_uses_managed_identity = true
  public_network_access_enabled = true # Required for zip deploy via SCM/Kudu endpoint

  app_settings = {
    PRIMARY_KEY_VAULT_URI                         = azurerm_key_vault.primary.vault_uri
    SECONDARY_KEY_VAULT_URI                       = azurerm_key_vault.secondary.vault_uri
    PRIMARY_KEY_VAULT_NAME                        = azurerm_key_vault.primary.name
    SECONDARY_KEY_VAULT_NAME                      = azurerm_key_vault.secondary.name
    FUNCTIONS_WORKER_RUNTIME                      = "python"
    # Linux Consumption requires URL-based package deployment.
    WEBSITE_RUN_FROM_PACKAGE                      = "https://salcmrkvprimaryfunc.blob.core.windows.net/deployments/functionapp.zip"
    WEBSITE_RUN_FROM_PACKAGE_BLOB_MI_RESOURCE_ID  = "SystemAssigned"
    AzureWebJobsStorage__accountName              = "salcmrkvprimaryfunc"
    AzureWebJobsStorage__credential               = "ManagedIdentity"
  }

  site_config {
    application_stack {
      python_version = "3.12"
    }
  }

  content_share_force_disabled = true # Disable auto-creation; create manually after RBAC roles are assigned

  identity {
    type = "SystemAssigned"
  }

  depends_on = [
    azurerm_storage_account.primary_func,
  ]
}

# RBAC role assignments for Function App's Managed Identity
resource "azurerm_role_assignment" "func_primary_blob" {
  scope                = azurerm_storage_account.primary_func.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_linux_function_app.primary.identity[0].principal_id
}

resource "azurerm_role_assignment" "func_primary_file" {
  scope                = azurerm_storage_account.primary_func.id
  role_definition_name = "Storage File Data SMB Share Contributor"
  principal_id         = azurerm_linux_function_app.primary.identity[0].principal_id
}

resource "azurerm_role_assignment" "func_primary_queue" {
  scope                = azurerm_storage_account.primary_func.id
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = azurerm_linux_function_app.primary.identity[0].principal_id
}

resource "azurerm_role_assignment" "func_primary_table" {
  scope                = azurerm_storage_account.primary_func.id
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_linux_function_app.primary.identity[0].principal_id
}

# Create the file share using ARM API (works without shared key access)
# azurerm_storage_share resource cannot be used because Azure Policy blocks shared_access_key_enabled
resource "null_resource" "func_primary_share" {
  provisioner "local-exec" {
    command = "az storage share-rm create --storage-account salcmrkvprimaryfunc --name func-lcmrkv-primary-share --quota 100 --resource-group rg-lcmrkv-primary"
  }

  depends_on = [
    azurerm_role_assignment.func_primary_blob,
    azurerm_role_assignment.func_primary_file,
  ]
}

# Note: The 'site' directory in the file share should be created by the Function App at runtime
# or manually using: az storage directory create --share-name func-lcmrkv-primary-share --name site --account-name salcmrkvprimaryfunc --auth-mode login --enable-file-backup-request-intent


resource "azurerm_storage_account" "secondary_func" {
  name                          = "salcmrkvsecondaryfunc"
  resource_group_name           = azurerm_resource_group.secondary.name
  location                      = azurerm_resource_group.secondary.location
  account_tier                  = "Standard"
  account_replication_type      = "LRS"
  public_network_access_enabled = true
  shared_access_key_enabled     = false
  # NOTE: shared_access_key_enabled is enforced to false by Azure Policy
  # File shares are created using ARM API (az storage share-rm) which doesn't require shared key access
}

# ============================================================================
# SECONDARY REGION - Service Plan, Function App, Storage RBAC, File Share
# ============================================================================

resource "azurerm_service_plan" "secondary" {
  name                = "asp-lcmrkv-secondary"
  location            = azurerm_resource_group.secondary.location
  resource_group_name = azurerm_resource_group.secondary.name
  os_type             = "Linux"
  sku_name            = "Y1"
}

resource "azurerm_linux_function_app" "secondary" {
  name                          = "func-lcmrkv-secondary"
  location                      = azurerm_resource_group.secondary.location
  resource_group_name           = azurerm_resource_group.secondary.name
  service_plan_id               = azurerm_service_plan.secondary.id
  storage_account_name          = azurerm_storage_account.secondary_func.name
  storage_uses_managed_identity = true
  public_network_access_enabled = true # Required for zip deploy via SCM/Kudu endpoint

  app_settings = {
    PRIMARY_KEY_VAULT_URI                         = azurerm_key_vault.primary.vault_uri
    SECONDARY_KEY_VAULT_URI                       = azurerm_key_vault.secondary.vault_uri
    PRIMARY_KEY_VAULT_NAME                        = azurerm_key_vault.primary.name
    SECONDARY_KEY_VAULT_NAME                      = azurerm_key_vault.secondary.name
    FUNCTIONS_WORKER_RUNTIME                      = "python"
    # Linux Consumption requires URL-based package deployment.
    WEBSITE_RUN_FROM_PACKAGE                      = "https://salcmrkvsecondaryfunc.blob.core.windows.net/deployments/functionapp.zip"
    WEBSITE_RUN_FROM_PACKAGE_BLOB_MI_RESOURCE_ID  = "SystemAssigned"
    AzureWebJobsStorage__accountName              = "salcmrkvsecondaryfunc"
    AzureWebJobsStorage__credential               = "ManagedIdentity"
  }

  site_config {
    application_stack {
      python_version = "3.12"
    }
  }

  content_share_force_disabled = true # Disable auto-creation; create manually after RBAC roles are assigned

  identity {
    type = "SystemAssigned"
  }

  depends_on = [
    azurerm_storage_account.secondary_func,
  ]
}

# RBAC role assignments for Secondary Function App's Managed Identity - Storage
resource "azurerm_role_assignment" "func_secondary_blob" {
  scope                = azurerm_storage_account.secondary_func.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_linux_function_app.secondary.identity[0].principal_id
}

resource "azurerm_role_assignment" "func_secondary_file" {
  scope                = azurerm_storage_account.secondary_func.id
  role_definition_name = "Storage File Data SMB Share Contributor"
  principal_id         = azurerm_linux_function_app.secondary.identity[0].principal_id
}

resource "azurerm_role_assignment" "func_secondary_queue" {
  scope                = azurerm_storage_account.secondary_func.id
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = azurerm_linux_function_app.secondary.identity[0].principal_id
}

resource "azurerm_role_assignment" "func_secondary_table" {
  scope                = azurerm_storage_account.secondary_func.id
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_linux_function_app.secondary.identity[0].principal_id
}

# Create the file share for secondary using ARM API (works without shared key access)
resource "null_resource" "func_secondary_share" {
  provisioner "local-exec" {
    command = "az storage share-rm create --storage-account salcmrkvsecondaryfunc --name func-lcmrkv-secondary-share --quota 100 --resource-group rg-lcmrkv-secondary"
  }

  depends_on = [
    azurerm_role_assignment.func_secondary_blob,
    azurerm_role_assignment.func_secondary_file,
  ]
}

# ============================================================================
# MANAGED IDENTITY ROLE ASSIGNMENTS
# ============================================================================

# Primary Function App - Key Vault Access
resource "azurerm_role_assignment" "func_primary_kv_primary_secret_officer" {
  scope                = azurerm_key_vault.primary.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = azurerm_linux_function_app.primary.identity[0].principal_id

  depends_on = [azurerm_linux_function_app.primary]
}

resource "azurerm_role_assignment" "func_primary_kv_secondary_secret_officer" {
  scope                = azurerm_key_vault.secondary.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = azurerm_linux_function_app.primary.identity[0].principal_id

  depends_on = [azurerm_linux_function_app.primary]
}


# Secondary Function App - Key Vault Access
resource "azurerm_role_assignment" "func_secondary_kv_primary_secret_officer" {
  scope                = azurerm_key_vault.primary.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = azurerm_linux_function_app.secondary.identity[0].principal_id

  depends_on = [azurerm_linux_function_app.secondary]
}

resource "azurerm_role_assignment" "func_secondary_kv_secondary_secret_officer" {
  scope                = azurerm_key_vault.secondary.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = azurerm_linux_function_app.secondary.identity[0].principal_id

  depends_on = [azurerm_linux_function_app.secondary]
}

# Event Grid needs Key Vault reader access to monitor for events
resource "azurerm_role_assignment" "evgt_primary_kv_reader" {
  scope                = azurerm_key_vault.primary.id
  role_definition_name = "Key Vault Reader"
  principal_id         = azurerm_eventgrid_system_topic.kv_primary.identity[0].principal_id

  depends_on = [azurerm_eventgrid_system_topic.kv_primary]
}

# Event Grid needs Key Vault reader access to monitor for events
resource "azurerm_role_assignment" "evgt_secondary_kv_reader" {
  scope                = azurerm_key_vault.secondary.id
  role_definition_name = "Key Vault Reader"
  principal_id         = azurerm_eventgrid_system_topic.kv_secondary.identity[0].principal_id

  depends_on = [azurerm_eventgrid_system_topic.kv_secondary]
}