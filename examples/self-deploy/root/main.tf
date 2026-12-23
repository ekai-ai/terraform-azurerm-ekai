# Root config that self-deploy.sh applies for the repo-root module. Provider
# versions repeat ../../../providers.tf so init locks them at the entry point.

terraform {
  # 1.9+ for cross-variable validations (and 1.7+ for for_each on import).
  required_version = "~> 1.9"

  # Partial config: terraform init -backend-config=../../../env/backend-<env>.tfbackend
  # after scripts/init-state-backend.sh <env> has created the storage.
  backend "azurerm" {}

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.9.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.1.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.0"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "~> 3.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

# tls.source = "file": the settings file names the certificate and key files,
# relative to the repo root (where env/ is) unless absolute -- not to this
# directory, which is where Terraform runs. A missing file becomes null here
# and fails the plan in modules/tls_secret instead of here, so a destroy still
# works after the files are gone.
locals {
  tls_files = var.tls.source == "file" ? {
    for k, p in { certificate_pem = var.tls.cert_file, private_key_pem = var.tls.key_file } :
    k => startswith(pathexpand(p), "/") ? pathexpand(p) : "${path.module}/../../../${p}"
  } : {}
}

module "infra" {
  source = "../../.."

  subscription_id                     = var.subscription_id
  purge_vault_on_destroy              = var.purge_vault_on_destroy
  region                              = var.region
  env_name                            = var.env_name
  resource_group_name                 = var.resource_group_name
  dns_zone                            = var.dns_zone
  secrets_name                        = var.secrets_name
  key_vault_name                      = var.key_vault_name
  namespace                           = var.namespace
  argocd_ingress_host                 = var.argocd_ingress_host
  tls_name                            = var.tls_name
  rbac_principal_ids                  = var.rbac_principal_ids
  cicd_provider                       = var.cicd_provider
  tags                                = var.tags
  manage_dns_zone                     = var.manage_dns_zone
  vnet_cidr                           = var.vnet_cidr
  pub_sub_1_a_cidr                    = var.pub_sub_1_a_cidr
  pri_sub_1_cidr                      = var.pri_sub_1_cidr
  pri_sub_2_cidr                      = var.pri_sub_2_cidr
  pri_sub_3_cidr                      = var.pri_sub_3_cidr
  network                             = var.network
  cluster_name                        = var.cluster_name
  cluster_version                     = var.cluster_version
  sku_tier                            = var.sku_tier
  zones                               = var.zones
  vm_size                             = var.vm_size
  system_node_pool_min_count          = var.system_node_pool_min_count
  system_node_pool_max_count          = var.system_node_pool_max_count
  app_vm_size                         = var.app_vm_size
  app_node_pool_min_count             = var.app_node_pool_min_count
  app_node_pool_max_count             = var.app_node_pool_max_count
  log_analytics_workspace_name        = var.log_analytics_workspace_name
  postgresql_version                  = var.postgresql_version
  postgres_flexible_server_sku_name   = var.postgres_flexible_server_sku_name
  postgres_flexible_server_storage_mb = var.postgres_flexible_server_storage_mb
  enable_ha                           = var.enable_ha
  geo_redundant_backup_enabled        = var.geo_redundant_backup_enabled
  create_acr                          = var.create_acr
  existing_acr_name                   = var.existing_acr_name
  ecr_mirror                          = var.ecr_mirror
  argocd_namespace                    = var.argocd_namespace
  argocd_admin_password_hashed        = var.argocd_admin_password_hashed
  acme_email                          = var.acme_email
  cluster_issuer_name                 = var.cluster_issuer_name
  charts                              = var.charts
  # Each source gets only its own settings: a Key Vault ID left in the
  # settings file after switching to another source is ignored, not passed on.
  tls = {
    source                     = var.tls.source
    key_vault_id               = var.tls.source == "key_vault" ? var.tls.key_vault_id : null
    key_vault_certificate_name = var.tls.source == "key_vault" ? var.tls.key_vault_certificate_name : null
  }
  tls_certificate = var.tls.source == "file" ? {
    certificate_pem = try(file(local.tls_files.certificate_pem), null)
    private_key_pem = try(file(local.tls_files.private_key_pem), null)
  } : null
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
}

# Non-self-service: the client seeds the master secret before the first full
# apply, so it's adopted rather than created. This has to stay in the root
# module: before Terraform 1.16, an import block in a child module either fails
# `terraform init` or is silently skipped.
import {
  for_each = var.cicd_provider == "none" ? [] : [1]
  to       = module.infra.module.platform.azurerm_key_vault_secret.master_non_self_service[0]
  id       = module.infra.master_secret_id
}
