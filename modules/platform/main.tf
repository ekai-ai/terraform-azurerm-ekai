locals {
  self_service = var.cicd_provider == "none"
  letsencrypt  = var.tls.source == "letsencrypt"

  common_tags = merge(var.tags, {
    env       = var.env_name
    layer     = "platform"
    managedBy = "terraform"
  })
}

# bcrypt() salts randomly on every call, so the hash is pinned in
# terraform_data; a plain local would change ArgoCD's admin secret every plan.
resource "random_password" "argocd_admin" {
  count   = local.self_service ? 1 : 0
  length  = 24
  special = false
}

resource "terraform_data" "argocd_admin_password_hashed" {
  count = local.self_service ? 1 : 0
  input = bcrypt(random_password.argocd_admin[0].result, 10)

  lifecycle {
    ignore_changes = [input]
  }
}

locals {
  argocd_admin_password_hashed = local.self_service ? terraform_data.argocd_admin_password_hashed[0].output : var.argocd_admin_password_hashed
}

module "nginx_ingress" {
  source        = "../nginx_ingress"
  chart_version = var.charts.ingress_nginx
}

# Both TLS sources produce the same secret (var.tls_name), which reflector
# copies into the app and ArgoCD namespaces.
module "cert-manager" {
  count = local.letsencrypt ? 1 : 0

  source              = "../cert-manager"
  resource_group_name = var.resource_group_name
  subscription_id     = var.subscription_id
  client_id           = var.cert_manager_uami_client_id
  dns_zone            = var.dns_zone
  tls_name            = var.tls_name
  namespace           = var.namespace
  argocd_namespace    = var.argocd_namespace
  acme_email          = var.acme_email
  cluster_issuer_name = var.cluster_issuer_name
  chart_version       = var.charts.cert_manager
  depends_on          = [module.nginx_ingress]
}

module "tls_secret" {
  count = local.letsencrypt ? 0 : 1

  source                     = "../tls_secret"
  certificate_source         = var.tls.source
  tls_name                   = var.tls_name
  target_namespaces          = [var.namespace, var.argocd_namespace]
  certificate_pem            = try(var.tls_certificate.certificate_pem, null)
  private_key_pem            = try(var.tls_certificate.private_key_pem, null)
  key_vault_id               = var.tls.key_vault_id
  key_vault_certificate_name = var.tls.key_vault_certificate_name
  eso_principal_id           = var.eso_principal_id
  tenant_id                  = var.tenant_id
  depends_on                 = [module.external_secrets]
}

module "reflector" {
  source        = "../reflector"
  chart_version = var.charts.reflector
  depends_on    = [module.nginx_ingress]
}

# Restarts annotated Deployments when their ESO-synced Secrets change, so Key
# Vault updates reach running pods without a manual rollout.
module "reloader" {
  source        = "../reloader"
  chart_version = var.reloader_chart_version
  depends_on    = [module.nginx_ingress]
}

module "external_secrets" {
  source                      = "../external_secrets"
  workload_identity_client_id = var.eso_app_client_id
  key_vault_uri               = "https://${var.key_vault_name}.vault.azure.net/"
  tenant_id                   = var.tenant_id
  chart_version               = var.eso_chart_version
  depends_on                  = [module.nginx_ingress]
}

module "argocd" {
  source                       = "../argocd"
  argocd_admin_password_hashed = local.argocd_admin_password_hashed
  argocd_ingress_host          = var.argocd_ingress_host
  argocd_namespace             = var.argocd_namespace
  tls_name                     = var.tls_name
  chart_version                = var.charts.argo_cd
  image_updater_chart_version  = var.charts.argocd_image_updater
  depends_on                   = [module.nginx_ingress, module.cert-manager, module.tls_secret]
}

module "redis" {
  source                 = "../redis"
  redis_namespace        = var.redis_namespace
  chart_version          = var.redis_chart_version
  replica_count          = var.redis_replica_count
  persistence_size       = var.redis_persistence_size
  storage_class          = var.redis_storage_class
  metrics_enabled        = var.redis_metrics_enabled
  network_policy_enabled = var.redis_network_policy_enabled
  depends_on             = [module.nginx_ingress]
}

# The ekai-saas chart's ERD/KEDA features need Neo4j.
module "neo4j" {
  source = "../neo4j"

  namespace      = var.neo4j_namespace
  chart_version  = var.neo4j_chart_version
  storage_size   = var.neo4j_storage_size
  storage_class  = var.neo4j_storage_class
  memory_request = var.neo4j_memory_request
  memory_limit   = var.neo4j_memory_limit
  cpu_request    = var.neo4j_cpu_request
  cpu_limit      = var.neo4j_cpu_limit

  depends_on = [module.nginx_ingress]
}

# KEDA is not installed here: AKS runs it as a managed add-on
# (keda_enabled in modules/aks), and a Helm-installed copy fails on the
# add-on's CRDs ("exists and cannot be imported ... 'aks-managed-keda'").

# Non-self-service: the client pre-seeds the master secret (DB credentials,
# argocd_admin_password_plain, github_*); it's read here and written back
# with the platform-derived values merged in.
data "azurerm_key_vault_secret" "db_credentials" {
  count        = local.self_service ? 0 : 1
  name         = var.secrets_name
  key_vault_id = var.key_vault_id
}

locals {
  master_creds                = local.self_service ? {} : jsondecode(data.azurerm_key_vault_secret.db_credentials[0].value)
  argocd_admin_password_plain = local.self_service ? random_password.argocd_admin[0].result : local.master_creds["argocd_admin_password_plain"]

  # Drops the MinIO keys older versions wrote, which would otherwise be read
  # back and kept forever. EKAI_BUCKET only while USE_MINIO is still "true":
  # after that the client may have set it to a real bucket.
  master_creds_without_minio = {
    for k, v in local.master_creds : k => v
    if !contains(["MINIO_ENDPOINT_URL", "MINIO_ACCESS_KEY", "MINIO_SECRET_ACCESS_KEY"], k)
    && !(k == "EKAI_BUCKET" && try(local.master_creds["USE_MINIO"], "") == "true")
  }
}

resource "random_id" "encryption_key" {
  count       = local.self_service ? 1 : 0
  byte_length = 32
}

# Used as .hex to match the `openssl rand -hex 32` format this secret is
# generated with by hand.
resource "random_id" "internal_service_secret" {
  count       = local.self_service ? 1 : 0
  byte_length = 32
}

locals {
  # Separate maps rather than null fields: jsonencode() would write nulls
  # into the secret.
  generated_argocd_creds = local.self_service ? {
    ARGOCD_USERNAME = "admin"
    ARGOCD_PASSWORD = local.argocd_admin_password_plain
  } : {}

  # AI_CORE_ENDPOINT is called server-to-server, so it's the in-cluster
  # Service name. FRONTEND__*_URL are used by the browser behind a strict CSP
  # and the frontend's reverse proxy, so they must be relative paths.
  generated_service_urls = local.self_service ? {
    FRONTEND_URL                   = "https://portal.${var.dns_zone}"
    AI_CORE_ENDPOINT               = "http://ekai-erd:9002"
    PLATFORM__BACKEND_INTERNAL_URL = "http://ekai-backend:3000"
    FRONTEND__BACKEND_URL          = "/api/"
    FRONTEND__AI_CORE_URL          = "/api/ai_core_ms/"
  } : {}

  # ENCRYPTION_KEY and PLATFORM__FERNET_KEY must be the same value: ai-core
  # and the backend decrypt each other's Fernet data. The "=" pads b64_url's
  # 43 chars to the 44-char form Fernet requires.
  generated_crypto_keys = local.self_service ? {
    ENCRYPTION_KEY                    = "${random_id.encryption_key[0].b64_url}="
    PLATFORM__JWT_SECRET              = random_id.encryption_key[0].b64_url
    PLATFORM__FERNET_KEY              = "${random_id.encryption_key[0].b64_url}="
    PLATFORM__INTERNAL_SERVICE_SECRET = random_id.internal_service_secret[0].hex
  } : {}

  safe_defaults = local.self_service ? {
    DECRYPTED_EKAI_TOKEN        = "EKAI@8008"
    NODE_ENV                    = "production"
    ENVIRONMENT                 = "production"
    PORT                        = "3000"
    PLATFORM__PORT              = "3000"
    CONFIG_ROOT                 = "/app/config"
    PLATFORM__APPLICATION_NAME  = "ekai"
    PLATFORM__DISABLE_SAME_SITE = "false"
    AI_CORE__BASE_PATH          = "/app/workspaces"
    AI_CORE__REDIS_DB           = "0"
    AI_CORE__REDIS_BUFFER_TIME  = "60"
    LOGS_GROUP_NAME             = "ekai/${var.env_name}"
  } : {}

  # Values only the client has. Blank for optional features (GitHub sync);
  # "REPLACE_ME" for ones the app needs: invite emails go through AWS SES on
  # every cloud.
  client_provided_placeholders = local.self_service ? {
    PLATFORM__EKAI_GITHUB_APP_ID          = ""
    PLATFORM__EKAI_GITHUB_APP_PRIVATE_KEY = ""
    FRONTEND__GITHUB_SYNC_APP_URL         = ""

    AWS_ACCESS_KEY_ID     = "REPLACE_ME"
    AWS_SECRET_ACCESS_KEY = "REPLACE_ME"
    SES_AWS_REGION        = "REPLACE_ME"
    AWS_SES_FROM_EMAIL    = "REPLACE_ME"
  } : {}
}

locals {
  # AWS_REGION is a dummy: the backend always builds an S3 client, which
  # refuses to start without a valid AWS region string. No file storage is
  # wired on Azure.
  platform_derived_values = {
    DATABASE_URL   = "postgresql://${var.backend_db_username}:${var.backend_db_password}@${var.postgres_fqdn}:5432/${var.backend_db_name}"
    REDIS_HOST     = module.redis.redis_host
    REDIS_PORT     = tostring(module.redis.redis_port)
    REDIS_USERNAME = "default"
    REDIS_PASSWORD = module.redis.redis_password
    REDIS_URI      = module.redis.redis_url
    USE_MINIO      = "false"
    AWS_REGION     = "us-east-1"
    NEO4J_URI      = module.neo4j.bolt_uri
    NEO4J_USERNAME = "neo4j"
    NEO4J_PASSWORD = module.neo4j.neo4j_password
  }
}

# Self-service reads nothing back, so without ignore_changes every apply would
# reset the client's values to "REPLACE_ME". ignore_changes can't be
# conditional, hence two resources.
resource "azurerm_key_vault_secret" "master_self_service" {
  count        = local.self_service ? 1 : 0
  name         = var.secrets_name
  key_vault_id = var.key_vault_id
  content_type = "application/json"

  value = jsonencode(merge(
    local.client_provided_placeholders,
    local.safe_defaults,
    local.generated_service_urls,
    local.generated_crypto_keys,
    local.generated_argocd_creds,
    local.platform_derived_values,
    var.secret_value_overrides,
  ))

  lifecycle {
    ignore_changes = [value]
  }

  tags = local.common_tags

  depends_on = [module.redis, module.neo4j]
}

# The client seeds this secret, so it's imported. The import block is in
# examples/self-deploy/root/main.tf: before Terraform 1.16, import blocks only
# work in the root module.
resource "azurerm_key_vault_secret" "master_non_self_service" {
  count        = local.self_service ? 0 : 1
  name         = var.secrets_name
  key_vault_id = var.key_vault_id
  content_type = "application/json"

  value = jsonencode(merge(local.master_creds_without_minio, local.platform_derived_values))

  tags = local.common_tags

  depends_on = [module.redis, module.neo4j]
}

# ── ECR mirror copy job (ecr_mirror.enabled only) — see modules/cluster's
#    "ECR mirror" section for the ACR side ─────────────────────────────────
module "ecr_mirror" {
  count           = var.ecr_mirror.enabled ? 1 : 0
  source          = "../ecr_mirror"
  subscription_id = var.subscription_id
  source_registry = var.ecr_mirror.source
  schedule        = var.ecr_mirror.schedule
  image_tags      = var.ecr_mirror.image_tags
  job             = var.ecr_mirror_job
}
