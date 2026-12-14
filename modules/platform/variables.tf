variable "subscription_id" {
  type        = string
  description = "Azure subscription ID — cert-manager's DNS01 azureDNS solver needs this embedded directly in its ClusterIssuer manifest."
}

variable "env_name" {
  description = "Environment slug (e.g. client1, qa, prod). Used in resource names and tags."
  type        = string
}

variable "resource_group_name" {
  description = "Pre-existing resource group (created out-of-band by scripts/init-state-backend.sh)."
  type        = string
}

# --- Key Vault ---
variable "key_vault_id" {
  description = "ID of the Key Vault holding the master secret."
  type        = string
}

variable "key_vault_name" {
  description = "Name of the Key Vault holding the master secret."
  type        = string
}

variable "tenant_id" {
  description = "Entra tenant ID ESO uses to authenticate to Key Vault."
  type        = string
}

variable "eso_app_client_id" {
  description = "Client ID of the ESO Entra app (sourced from the cluster submodule's key_vault module output)."
  type        = string
}

variable "eso_principal_id" {
  description = "Principal ID of ESO's managed identity. Granted read on the client's certificate when tls.source = \"key_vault\"."
  type        = string
}

variable "cert_manager_uami_client_id" {
  description = "Client ID of the cert-manager UAMI (sourced from the cluster submodule's aks module output). Null unless tls.source = \"letsencrypt\"."
  type        = string
  default     = null
}

# --- PostgreSQL ---
variable "postgres_fqdn" {
  description = "PostgreSQL server FQDN, written into DATABASE_URL in the master secret."
  type        = string
}

variable "backend_db_username" {
  description = "Backend database user, written into DATABASE_URL in the master secret."
  type        = string
  sensitive   = true
}

variable "backend_db_password" {
  description = "Backend database password, written into DATABASE_URL in the master secret."
  type        = string
  sensitive   = true
}

variable "backend_db_name" {
  description = "Backend database name, written into DATABASE_URL in the master secret."
  type        = string
}

variable "secrets_name" {
  type        = string
  description = "Master Key Vault secret name. Self-service: Terraform creates it fresh. Non-self-service: client pre-populates DB creds + argocd_admin_password_plain + github_token/username/email; this submodule reads those, deploys the platform, then writes back the merged secret with platform-derived values (DATABASE_URL, REDIS_*) added."
}

variable "cicd_provider" {
  description = "CI/CD provider: \"none\" (self-service: Terraform generates the master secret and DB credentials) or \"github_actions\" (reads the client's pre-seeded master Key Vault secret)."
  type        = string
  default     = "none"
  validation {
    condition     = contains(["github_actions", "none"], var.cicd_provider)
    error_message = "cicd_provider must be 'github_actions' or 'none'."
  }
}

variable "namespace" {
  type        = string
  description = "K8s namespace where app workloads run (e.g. ekai-saas)."
}

# --- ArgoCD ---
variable "argocd_namespace" {
  description = "Kubernetes namespace ArgoCD is installed in."
  type        = string
  default     = "argocd"
}

variable "argocd_admin_password_hashed" {
  description = "Bcrypt-hashed ArgoCD admin password. Ignored when cicd_provider = \"none\" — generated directly instead."
  type        = string
  sensitive   = true
  default     = ""
}

variable "argocd_ingress_host" {
  description = "Hostname for the ArgoCD ingress / the ArgoCD Terraform provider's connection target."
  type        = string
}

# --- DNS / TLS ---
variable "dns_zone" {
  description = "DNS zone for this env (e.g. client1.ekai.ai)."
  type        = string
}

variable "tls_name" {
  description = "Name of the Kubernetes Secret holding the wildcard TLS certificate, which reflector copies into the app and ArgoCD namespaces."
  type        = string
}

variable "tls" {
  description = "Where the wildcard certificate comes from -- see the root variable of the same name."
  type = object({
    source                     = string
    key_vault_id               = optional(string)
    key_vault_certificate_name = optional(string)
  })
}

variable "tls_certificate" {
  description = "PEM certificate + private key, tls.source = \"file\" only -- see the root variable of the same name."
  type = object({
    certificate_pem = string
    private_key_pem = string
  })
  default   = null
  sensitive = true
}

variable "acme_email" {
  description = "Email address registered with Let's Encrypt for certificate expiry notifications. tls.source = \"letsencrypt\" only."
  type        = string
  default     = null
}

variable "cluster_issuer_name" {
  description = "Which ClusterIssuer the wildcard Certificate uses — see modules/cert-manager. Default is staging to avoid Let's Encrypt's production rate limit during repeated apply/destroy cycles."
  type        = string
  default     = "letsencrypt-staging"
}

# --- Redis ---
variable "redis_namespace" {
  description = "Kubernetes namespace Redis is installed in."
  type        = string
  default     = "redis"
}

variable "redis_chart_version" {
  description = "Bitnami Redis Helm chart version. 24.1.0+ bundles the RediSearch/RedisJSON modules in Bitnami's own image (see modules/redis)."
  type        = string
  default     = "24.1.0"
}

variable "reloader_chart_version" {
  description = "Stakater Reloader Helm chart version — auto-restarts pods when K8s Secrets change"
  type        = string
  default     = "1.2.0"
}

variable "eso_chart_version" {
  description = "External Secrets Operator Helm chart version."
  type        = string
  default     = "0.10.7"
}

variable "charts" {
  description = "Helm chart versions for the platform charts -- see the root variable of the same name."
  type = object({
    argo_cd              = string
    argocd_image_updater = string
    cert_manager         = string
    ingress_nginx        = string
    reflector            = string
  })
}

variable "redis_replica_count" {
  description = "Number of Redis read replicas alongside the master."
  type        = number
  default     = 3
}

variable "redis_persistence_size" {
  description = "Size of each Redis persistent volume (e.g. 8Gi)."
  type        = string
  default     = "8Gi"
}

variable "redis_storage_class" {
  description = "StorageClass for the Redis persistent volumes."
  type        = string
  default     = "managed-premium"
}

variable "redis_metrics_enabled" {
  description = "Enable the Redis chart's Prometheus metrics exporter."
  type        = bool
  default     = false
}

variable "redis_network_policy_enabled" {
  description = "Create the Redis chart's NetworkPolicy."
  type        = bool
  default     = true
}

# --- Neo4j ---
variable "neo4j_namespace" {
  description = "Kubernetes namespace Neo4j is installed in."
  type        = string
  default     = "neo4j"
}

variable "neo4j_chart_version" {
  description = "Neo4j Helm chart version."
  type        = string
  default     = "5.26.0"
}

variable "neo4j_storage_size" {
  description = "Size of the Neo4j data volume (e.g. 20Gi)."
  type        = string
  default     = "20Gi"
}

variable "neo4j_storage_class" {
  description = "StorageClass for the Neo4j data volume. null uses AKS's default StorageClass. A PVC's class can't change after it's created, so don't set this on an install that already has one."
  type        = string
  default     = null
}

variable "neo4j_memory_request" {
  description = "Memory request for the Neo4j pod (e.g. 2Gi)."
  type        = string
  default     = "2Gi"
}

variable "neo4j_memory_limit" {
  description = "Memory limit for the Neo4j pod (e.g. 4Gi)."
  type        = string
  default     = "4Gi"
}

variable "neo4j_cpu_request" {
  description = "CPU request for the Neo4j pod (e.g. 500m)."
  type        = string
  default     = "500m"
}

variable "neo4j_cpu_limit" {
  description = "CPU limit for the Neo4j pod (cores, e.g. 2)."
  type        = string
  default     = "2"
}

variable "secret_value_overrides" {
  description = "Escape hatch for any key in the master Key Vault secret (cicd_provider = \"none\" only) that doesn't have its own dedicated variable — merged on top of every computed/default value, so it wins on conflicts. Same effect as editing the secret via the Azure CLI after apply, but survives a full destroy/re-apply."
  type        = map(string)
  default     = {}
}

variable "tags" {
  description = "Common tags. Layer-specific tags are merged on top."
  type        = map(string)
  default     = {}
}

variable "ecr_mirror" {
  description = "Copy of a public ECR registry in the ACR. See the root module's ecr_mirror."
  type = object({
    enabled    = bool
    source     = string
    schedule   = string
    image_tags = list(string)
  })
}

variable "ecr_mirror_job" {
  description = "modules/cluster's ecr_mirror_job output (null when ecr_mirror is off)."
  type = object({
    acr_name           = string
    prefix             = string
    client_id          = string
    namespace          = string
    service_account    = string
    image_repositories = list(string)
    chart_repositories = list(string)
  })
  default = null
}
