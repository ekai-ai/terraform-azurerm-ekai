# --- Identity ---
variable "region" {
  type        = string
  description = "Azure region for all resources in this submodule."
}

variable "env_name" {
  type        = string
  description = "Env identifier (dev, prod, client1, ...)."
}

variable "resource_group_name" {
  type        = string
  description = "Pre-existing resource group (created out-of-band by scripts/init-state-backend.sh)."
}

# --- Networking ---
variable "vnet_cidr" {
  description = "Address space of the VNet created when network.vnet_id is unset (CIDR)."
  type        = string
  default     = "10.0.0.0/16"
}

variable "pub_sub_1_a_cidr" {
  description = "Public subnet of the created VNet (CIDR). Unused with network.vnet_id."
  type        = string
  default     = "10.0.1.0/24"
}

variable "pri_sub_1_cidr" {
  description = "AKS node subnet of the created VNet (CIDR). Unused with network.vnet_id."
  type        = string
  default     = "10.0.4.0/22"
}

variable "pri_sub_2_cidr" {
  description = "PostgreSQL subnet of the created VNet, delegated to Flexible Server (CIDR). Unused with network.vnet_id."
  type        = string
  default     = "10.0.8.0/22"
}

variable "pri_sub_3_cidr" {
  description = "Spare private subnet of the created VNet (CIDR). Unused with network.vnet_id."
  type        = string
  default     = "10.0.16.0/22"
}

variable "network" {
  description = "The client's own VNet, subnets and PostgreSQL private DNS zone (null vnet_id: create one from the CIDRs above), the network plugin mode and the cluster's internal ranges -- see the root variable of the same name."
  type = object({
    vnet_id                      = optional(string)
    aks_subnet_id                = optional(string)
    postgres_subnet_id           = optional(string)
    aks_subnet_cidr              = optional(string)
    postgres_subnet_cidr         = optional(string)
    postgres_private_dns_zone_id = optional(string)
    plugin_mode                  = optional(string, "")
    pod_cidr                     = optional(string, "10.244.0.0/16")
    service_cidr                 = optional(string, "10.1.0.0/16")
    dns_service_ip               = optional(string, "10.1.0.10")
  })
  default  = {}
  nullable = false
}

# --- AKS ---
variable "cluster_name" {
  description = "AKS cluster name."
  type        = string
}

variable "cluster_version" {
  description = "Kubernetes version. Null uses AKS's default version for the region at creation."
  type        = string
  default     = null
}

variable "sku_tier" {
  description = "AKS pricing tier -- \"Standard\" (SLA-backed, production) or \"Free\" (no SLA, dev/test)."
  type        = string
  default     = "Standard"
}

variable "zones" {
  description = "Availability zones for both AKS node pools. Defaults to all three; set to [] for a region with no zone support."
  type        = list(string)
  default     = ["1", "2", "3"]
}

variable "vm_size" {
  description = "VM SKU for the system node pool."
  type        = string
}

variable "system_node_pool_min_count" {
  type        = number
  description = "Min nodes for the system pool (critical kube-system addons only)."
  default     = 1
}

variable "system_node_pool_max_count" {
  type        = number
  description = "Max nodes for the system pool."
  default     = 3
}

variable "app_vm_size" {
  type        = string
  description = "VM SKU for the app (user) node pool where all workloads run."
}

variable "app_node_pool_min_count" {
  type        = number
  description = "Min nodes for the app pool."
}

variable "app_node_pool_max_count" {
  type        = number
  description = "Max nodes for the app pool."
}

# --- Observability ---
variable "log_analytics_workspace_name" {
  description = "Log Analytics workspace for AKS monitoring."
  type        = string
}

# --- PostgreSQL ---
variable "postgresql_version" {
  description = "PostgreSQL Flexible Server major version (e.g. 15)."
  type        = string
}

variable "postgres_flexible_server_sku_name" {
  description = "PostgreSQL Flexible Server SKU. Burstable doesn't support HA, so use it only with enable_ha = false."
  type        = string
}

variable "postgres_flexible_server_storage_mb" {
  description = "PostgreSQL Flexible Server storage size in MB."
  type        = number
}

variable "enable_ha" {
  description = "Enable PostgreSQL zone-redundant HA (standby in a different availability zone). Requires a General Purpose/Memory Optimized SKU."
  type        = bool
  default     = true
}

variable "geo_redundant_backup_enabled" {
  description = "Copy PostgreSQL backups to the paired region. Roughly doubles backup storage cost."
  type        = bool
  default     = true
}

variable "postgres" {
  description = "PostgreSQL backup retention, maintenance window and delete lock (see the root module's postgres variable)."
  type = object({
    backup_retention_days = number
    maintenance_window = object({
      day_of_week  = number
      start_hour   = number
      start_minute = number
    })
    delete_lock = bool
  })
}

# --- Key Vault ---
variable "key_vault_name" {
  type        = string
  description = "Key Vault name to create. Globally unique within Azure."
}

variable "secrets_name" {
  type        = string
  description = "Master Key Vault secret name holding DB credentials + (non-self-service only) argocd_admin_password_plain/github_token. Ignored for DB credentials when cicd_provider = \"none\" -- self-service generates those directly instead."
}

variable "rbac_principal_ids" {
  type        = list(string)
  default     = []
  description = "Extra objectIds (additional admins) granted Key Vault Secrets Officer on top of the deploying caller, which always gets it."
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

# --- DNS ---
variable "dns_zone_id" {
  description = "The DNS zone's ID (module.bootstrap): cert-manager's identity gets DNS Zone Contributor on it."
  type        = string
}

variable "cert_manager_enabled" {
  description = "Create cert-manager's managed identity -- only Let's Encrypt (tls.source = \"letsencrypt\") needs it."
  type        = bool
  default     = true
}

# --- ACR ---
variable "create_acr" {
  type        = bool
  default     = true
  description = "When true, creates a new ACR and grants AcrPull to the AKS kubelet. When false, uses the existing registry specified by existing_acr_name — no new registry is created."
}

variable "existing_acr_name" {
  type        = string
  default     = null
  description = "Required when create_acr = false. Name of the existing ACR to use (must be in the same resource group)."
}

# --- Tags ---
variable "tags" {
  type        = map(string)
  default     = {}
  description = "Common tags applied to all resources."
}
