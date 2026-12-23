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

# ── ECR mirror (ecr_mirror.enabled only) ─────────────────────────────────────
# A copy of Ekai's public ECR registry in the ACR, under
# ekai-<env_name>-mirror/. modules/ecr_mirror (from the platform submodule)
# runs a CronJob that copies it with `az acr import`, a copy that the ACR
# does server-side: every app image tag in ecr_mirror.image_tags again on
# each run (they move, as `latest` does), and every chart version that the
# ACR does not have yet.
#
# Not an ACR artifact cache rule: the cache only lists the tags that it
# already holds and does not pick up new ones, so ArgoCD's
# helm_chart_version = "*" would never see a new chart release. Azure also
# does not document whether a cached `latest` is refreshed when the tag
# moves.
#
# The prefix carries env_name because an existing ACR (create_acr = false)
# can serve several environments.
locals {
  ecr_mirror_prefix = "ekai-${var.env_name}-mirror"

  # Paths under ecr_mirror.source. The images are the ones Image Updater
  # watches: keep them in step with modules/microservices_CD's
  # image_updater_images.
  ecr_mirror_image_repositories = [
    "ekai/ekai-backend",
    "ekai/ekai-frontend",
    "ekai/ekai-erd",
    "ekai/ekai-document-worker",
    "ekai/ekai-profile-worker",
  ]
  ecr_mirror_chart_repositories = ["ekai-helm/ekai-saas"]
}

# Identity of the copy job (workload identity, like ESO's).
resource "azurerm_user_assigned_identity" "ecr_mirror" {
  count               = var.ecr_mirror.enabled ? 1 : 0
  name                = "${var.env_name}-ecr-mirror-uami"
  resource_group_name = var.resource_group_name
  location            = var.region
  tags                = local.common_tags
}

resource "azurerm_federated_identity_credential" "ecr_mirror" {
  count               = var.ecr_mirror.enabled ? 1 : 0
  name                = "ecr-mirror-aks-${var.env_name}"
  resource_group_name = var.resource_group_name
  parent_id           = azurerm_user_assigned_identity.ecr_mirror[0].id

  audience = ["api://AzureADTokenExchange"]
  issuer   = module.aks.oidc_issuer_url
  subject  = "system:serviceaccount:${local.ecr_mirror_namespace}:${local.ecr_mirror_service_account}"
}

locals {
  # Must match modules/ecr_mirror's namespace and ServiceAccount.
  ecr_mirror_namespace       = "ecr-mirror"
  ecr_mirror_service_account = "ecr-mirror"
}

# The narrowest built-in role for `az acr import`: import, plus reading
# repositories and tags (to find the chart versions still missing). It
# cannot push or delete, and it covers the whole registry, because it does
# not support repository-scoped ABAC conditions.
resource "azurerm_role_assignment" "ecr_mirror_importer" {
  count                            = var.ecr_mirror.enabled ? 1 : 0
  scope                            = local.acr_id
  role_definition_name             = "Container Registry Data Importer and Data Reader"
  principal_id                     = azurerm_user_assigned_identity.ecr_mirror[0].principal_id
  skip_service_principal_aad_check = true
}

resource "azurerm_role_assignment" "ecr_mirror_kubelet_pull" {
  count                            = var.ecr_mirror.enabled && !var.create_acr ? 1 : 0
  scope                            = local.acr_id
  role_definition_name             = "AcrPull"
  principal_id                     = module.aks.kubelet_identity_object_id
  skip_service_principal_aad_check = true
}

resource "time_sleep" "ecr_mirror_propagation" {
  count           = var.ecr_mirror.enabled ? 1 : 0
  create_duration = "120s"

  depends_on = [
    azurerm_federated_identity_credential.ecr_mirror,
    azurerm_role_assignment.ecr_mirror_importer,
    azurerm_role_assignment.ecr_mirror_kubelet_pull,
  ]
}

# ArgoCD (the chart) and Image Updater (the images) cannot use the kubelet's
# AcrPull, so they share an ACR token that can only read the mirrored
# repositories. cicd passes it on.
resource "azurerm_container_registry_scope_map" "ecr_mirror_pull" {
  count                   = var.ecr_mirror.enabled ? 1 : 0
  name                    = substr("ekai-${var.env_name}-mirror-pull", 0, 50)
  container_registry_name = local.acr_name
  resource_group_name     = var.resource_group_name
  actions = flatten([
    for repo in concat(local.ecr_mirror_image_repositories, local.ecr_mirror_chart_repositories) : [
      "repositories/${local.ecr_mirror_prefix}/${repo}/content/read",
      "repositories/${local.ecr_mirror_prefix}/${repo}/metadata/read",
    ]
  ])
}

resource "azurerm_container_registry_token" "ecr_mirror_pull" {
  count                   = var.ecr_mirror.enabled ? 1 : 0
  name                    = substr("ekai-${var.env_name}-mirror-pull", 0, 50)
  container_registry_name = local.acr_name
  resource_group_name     = var.resource_group_name
  scope_map_id            = azurerm_container_registry_scope_map.ecr_mirror_pull[0].id
}

# No expiry: nothing rotates this password, and an expired one silently stops
# ArgoCD and Image Updater. Re-create it with `terraform apply -replace` to
# rotate.
resource "azurerm_container_registry_token_password" "ecr_mirror_pull" {
  count                       = var.ecr_mirror.enabled ? 1 : 0
  container_registry_token_id = azurerm_container_registry_token.ecr_mirror_pull[0].id

  password1 {}
}
