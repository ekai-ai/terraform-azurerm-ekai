# Composes bootstrap, cluster and platform in one apply. cicd is a separate
# apply (./cicd/): the argocd provider needs the ArgoCD admin password that
# module.platform generates here, and a provider can only be configured from
# values known before apply, so cicd reads it via terraform_remote_state.

locals {
  # Must match ./cicd/main.tf's derivation of the same value.
  secrets_name = coalesce(var.secrets_name, "ekai-${var.env_name}")

  # Key Vault names are globally unique and max 24 chars, so the subscription
  # ID is folded in. Its hyphens are stripped so the cut can't leave a
  # trailing or double hyphen, which Azure rejects.
  key_vault_name = coalesce(var.key_vault_name, substr("ekai-${var.env_name}-${replace(data.azurerm_client_config.current.subscription_id, "-", "")}", 0, 24))

  tls_name            = coalesce(var.tls_name, "${var.env_name}-ekai-wildcard-tls")
  argocd_ingress_host = coalesce(var.argocd_ingress_host, "argocd.${var.dns_zone}")

  cluster_name                 = coalesce(var.cluster_name, "ekai-saas-aks-${var.env_name}")
  log_analytics_workspace_name = coalesce(var.log_analytics_workspace_name, "ekaiaksworkspace-${var.env_name}")
}

data "azurerm_client_config" "current" {}

module "bootstrap" {
  source = "./modules/bootstrap"

  env_name            = var.env_name
  resource_group_name = var.resource_group_name
  dns_zone            = var.dns_zone
  manage_dns_zone     = var.manage_dns_zone
  rbac_principal_ids  = var.rbac_principal_ids
  tags                = var.tags
}

# No module-level depends_on on bootstrap: that defers every data source in
# the cluster module to apply time whenever bootstrap has a change pending, so
# IDs read from data sources (a client's VNet and subnets) come out unknown
# and their resources plan as replaced -- the database among them. What the
# cluster needs from bootstrap, the DNS zone's ID, comes in as a value.
module "cluster" {
  source = "./modules/cluster"

  region                              = var.region
  env_name                            = var.env_name
  resource_group_name                 = var.resource_group_name
  vnet_cidr                           = var.vnet_cidr
  pub_sub_1_a_cidr                    = var.pub_sub_1_a_cidr
  pri_sub_1_cidr                      = var.pri_sub_1_cidr
  pri_sub_2_cidr                      = var.pri_sub_2_cidr
  pri_sub_3_cidr                      = var.pri_sub_3_cidr
  network                             = var.network
  cluster_name                        = local.cluster_name
  cluster_version                     = var.cluster_version
  sku_tier                            = var.sku_tier
  zones                               = var.zones
  vm_size                             = var.vm_size
  system_node_pool_min_count          = var.system_node_pool_min_count
  system_node_pool_max_count          = var.system_node_pool_max_count
  app_vm_size                         = var.app_vm_size
  app_node_pool_min_count             = var.app_node_pool_min_count
  app_node_pool_max_count             = var.app_node_pool_max_count
  log_analytics_workspace_name        = local.log_analytics_workspace_name
  postgresql_version                  = var.postgresql_version
  postgres_flexible_server_sku_name   = var.postgres_flexible_server_sku_name
  postgres_flexible_server_storage_mb = var.postgres_flexible_server_storage_mb
  enable_ha                           = var.enable_ha
  geo_redundant_backup_enabled        = var.geo_redundant_backup_enabled
  key_vault_name                      = local.key_vault_name
  secrets_name                        = local.secrets_name
  rbac_principal_ids                  = var.rbac_principal_ids
  cicd_provider                       = var.cicd_provider
  dns_zone_id                         = module.bootstrap.dns_zone_id
  cert_manager_enabled                = var.tls.source == "letsencrypt"
  create_acr                          = var.create_acr
  existing_acr_name                   = var.existing_acr_name
  ecr_mirror                          = var.ecr_mirror
  tags                                = var.tags
}

module "platform" {
  source     = "./modules/platform"
  depends_on = [module.cluster]

  subscription_id              = var.subscription_id
  env_name                     = var.env_name
  resource_group_name          = var.resource_group_name
  secrets_name                 = local.secrets_name
  cicd_provider                = var.cicd_provider
  namespace                    = var.namespace
  argocd_namespace             = var.argocd_namespace
  argocd_admin_password_hashed = var.argocd_admin_password_hashed
  argocd_ingress_host          = local.argocd_ingress_host
  dns_zone                     = var.dns_zone
  tls_name                     = local.tls_name
  tls                          = var.tls
  tls_certificate              = var.tls_certificate
  acme_email                   = var.acme_email
  cluster_issuer_name          = var.cluster_issuer_name
  charts                       = var.charts
  redis_namespace              = var.redis_namespace
  redis_chart_version          = var.redis_chart_version
  reloader_chart_version       = var.reloader_chart_version
  eso_chart_version            = var.eso_chart_version
  redis_replica_count          = var.redis_replica_count
  redis_persistence_size       = var.redis_persistence_size
  redis_storage_class          = var.redis_storage_class
  redis_metrics_enabled        = var.redis_metrics_enabled
  redis_network_policy_enabled = var.redis_network_policy_enabled
  neo4j_namespace              = var.neo4j_namespace
  neo4j_chart_version          = var.neo4j_chart_version
  neo4j_storage_size           = var.neo4j_storage_size
  neo4j_storage_class          = var.neo4j_storage_class
  neo4j_memory_request         = var.neo4j_memory_request
  neo4j_memory_limit           = var.neo4j_memory_limit
  neo4j_cpu_request            = var.neo4j_cpu_request
  neo4j_cpu_limit              = var.neo4j_cpu_limit
  secret_value_overrides       = var.secret_value_overrides
  tags                         = var.tags

  key_vault_id                = module.cluster.key_vault_id
  key_vault_name              = module.cluster.key_vault_name
  tenant_id                   = module.cluster.tenant_id
  eso_app_client_id           = module.cluster.eso_app_client_id
  eso_principal_id            = module.cluster.eso_principal_id
  cert_manager_uami_client_id = module.cluster.cert_manager_uami_client_id
  postgres_fqdn               = module.cluster.postgres_fqdn
  backend_db_username         = module.cluster.backend_db_username
  backend_db_password         = module.cluster.backend_db_password
  backend_db_name             = module.cluster.backend_db_name
  ecr_mirror                  = var.ecr_mirror
  ecr_mirror_job              = module.cluster.ecr_mirror_job
}
