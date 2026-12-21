# Non-self-service reads DB credentials from the master secret in the vault
# this module creates, so it needs two applies: first
# `-target=module.infra.module.cluster.module.key_vault`, then the client
# seeds var.secrets_name, then a full apply.

locals {
  common_tags = merge(var.tags, {
    env       = var.env_name
    layer     = "cluster"
    managedBy = "terraform"
  })
  self_service = var.cicd_provider == "none"
}

module "log_analytics_workspace" {
  source              = "../log_analytics"
  name                = var.log_analytics_workspace_name
  region              = var.region
  resource_group_name = var.resource_group_name
  tags                = local.common_tags
}

module "vnet" {
  source              = "../vnet"
  region              = var.region
  cluster_name        = var.cluster_name
  resource_group_name = var.resource_group_name
  vnet_cidr           = var.vnet_cidr
  pub_sub_1_a_cidr    = var.pub_sub_1_a_cidr
  pri_sub_1_cidr      = var.pri_sub_1_cidr
  pri_sub_2_cidr      = var.pri_sub_2_cidr
  pri_sub_3_cidr      = var.pri_sub_3_cidr
  tags                = local.common_tags

  existing = var.network.vnet_id == null ? null : {
    vnet_id              = var.network.vnet_id
    aks_subnet_id        = var.network.aks_subnet_id
    postgres_subnet_id   = var.network.postgres_subnet_id
    aks_subnet_cidr      = var.network.aks_subnet_cidr
    postgres_subnet_cidr = var.network.postgres_subnet_cidr
  }
}

# AKS's oms_agent lookup races the new workspace's replication and fails with
# ResourceNotFound. 60s is empirically safe; 30s is borderline in some regions.
resource "time_sleep" "wait_for_la_workspace_propagation" {
  depends_on      = [module.log_analytics_workspace]
  create_duration = "60s"
}

module "aks" {
  source             = "../aks"
  cluster_name       = var.cluster_name
  region             = var.region
  vm_size            = var.vm_size
  cluster_version    = var.cluster_version
  sku_tier           = var.sku_tier
  zones              = var.zones
  subnet_id          = module.vnet.aks_subnet_id
  subnet_prefixes    = module.vnet.aks_subnet_prefixes
  vnet_address_space = module.vnet.address_space
  byo_vnet           = var.network.vnet_id != null
  network = {
    plugin_mode    = var.network.plugin_mode
    pod_cidr       = var.network.pod_cidr
    service_cidr   = var.network.service_cidr
    dns_service_ip = var.network.dns_service_ip
  }
  resource_group_name        = var.resource_group_name
  log_analytics_workspace_id = module.log_analytics_workspace.id
  system_node_pool_min_count = var.system_node_pool_min_count
  system_node_pool_max_count = var.system_node_pool_max_count
  app_vm_size                = var.app_vm_size
  app_node_pool_min_count    = var.app_node_pool_min_count
  app_node_pool_max_count    = var.app_node_pool_max_count
  dns_zone_id                = var.dns_zone_id
  cert_manager_enabled       = var.cert_manager_enabled
  env_name                   = var.env_name
  tags                       = local.common_tags
  # The implicit dependency via log_analytics_workspace_id doesn't include
  # the propagation wait.
  depends_on = [time_sleep.wait_for_la_workspace_propagation]
}

# Right after AKS reports Succeeded, its API server can still fail the first
# Helm calls with "context deadline exceeded" / "http2: client connection
# lost". module.platform depends on module.cluster, so it waits for this.
resource "time_sleep" "wait_for_aks_api_propagation" {
  depends_on      = [module.aks]
  create_duration = "60s"
}

# Here rather than in bootstrap because ESO's federated credential needs
# AKS's OIDC issuer URL.
module "key_vault" {
  source              = "../key_vault"
  env_name            = var.env_name
  key_vault_name      = var.key_vault_name
  resource_group_name = var.resource_group_name
  region              = var.region
  rbac_principal_ids  = var.rbac_principal_ids
  aks_oidc_issuer_url = module.aks.oidc_issuer_url
  secret_name         = var.secrets_name
}

data "azurerm_key_vault_secret" "db_credentials" {
  count        = local.self_service ? 0 : 1
  name         = var.secrets_name
  key_vault_id = module.key_vault.id
}

resource "random_password" "backend_db" {
  count   = local.self_service ? 1 : 0
  length  = 24
  special = false
}

locals {
  db_creds = local.self_service ? {} : jsondecode(data.azurerm_key_vault_secret.db_credentials[0].value)

  backend_db_username = local.self_service ? "ekai_backend" : local.db_creds["backend_db_username"]
  backend_db_password = local.self_service ? random_password.backend_db[0].result : local.db_creds["backend_db_password"]
  backend_db_name     = local.self_service ? "ekai_backend" : local.db_creds["backend_db_name"]
}

module "postgresql_server" {
  source                              = "../postgresql_server"
  region                              = var.region
  vnet_id                             = module.vnet.vnet_id
  subnet_id                           = module.vnet.postgres_subnet_id
  private_dns_zone_id                 = var.network.postgres_private_dns_zone_id
  postgres_flexible_server_sku_name   = var.postgres_flexible_server_sku_name
  postgres_flexible_server_storage_mb = var.postgres_flexible_server_storage_mb
  resource_group_name                 = var.resource_group_name
  postgresql_version                  = var.postgresql_version
  enable_ha                           = var.enable_ha
  # Subscriptions with a restricted zone set need Postgres pinned to AKS's
  # zones rather than auto-assigned.
  zones                        = var.zones
  geo_redundant_backup_enabled = var.geo_redundant_backup_enabled
  backup_retention_days        = var.postgres.backup_retention_days
  maintenance_window           = var.postgres.maintenance_window
  delete_lock                  = var.postgres.delete_lock
  env_name                     = var.env_name
  backend_db_username          = local.backend_db_username
  backend_db_password          = local.backend_db_password
  backend_db_name              = local.backend_db_name
  tags                         = local.common_tags
}

module "acr" {
  count                          = var.create_acr ? 1 : 0
  source                         = "../acr"
  env_name                       = var.env_name
  resource_group_name            = var.resource_group_name
  region                         = var.region
  aks_kubelet_identity_object_id = module.aks.kubelet_identity_object_id
  tags                           = local.common_tags
}

data "azurerm_container_registry" "existing" {
  count               = var.create_acr ? 0 : 1
  name                = var.existing_acr_name
  resource_group_name = var.resource_group_name
}

locals {
  acr_id           = var.create_acr ? module.acr[0].id : data.azurerm_container_registry.existing[0].id
  acr_name         = var.create_acr ? module.acr[0].name : data.azurerm_container_registry.existing[0].name
  acr_login_server = var.create_acr ? module.acr[0].login_server : data.azurerm_container_registry.existing[0].login_server
}
