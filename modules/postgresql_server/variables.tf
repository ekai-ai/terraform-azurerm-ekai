variable "resource_group_name" {
  description = "Resource group that owns the PostgreSQL Flexible Server."
  type        = string
}

variable "region" {
  description = "Azure region for the PostgreSQL Flexible Server."
  type        = string
}

variable "env_name" {
  description = "Environment identifier (knowledge, beta, test, ...) used in resource naming."
  type        = string
}

variable "subnet_id" {
  description = "ID of the delegated private subnet where the server is injected."
  type        = string
}

variable "private_dns_zone_id" {
  description = "An existing private DNS zone for the server's address (null: create one here and link it to vnet_id)."
  type        = string
  default     = null
}

variable "vnet_id" {
  description = "ID of the VNet, used for the private DNS zone VNet link."
  type        = string
}

variable "postgresql_version" {
  description = "PostgreSQL major version (e.g. \"15\")."
  type        = string
}

variable "postgres_flexible_server_sku_name" {
  description = "SKU for the PostgreSQL Flexible Server (e.g. B_Standard_B2ms, GP_Standard_D2s_v3)."
  type        = string
}

variable "postgres_flexible_server_storage_mb" {
  description = "Storage size in MB for the PostgreSQL Flexible Server."
  type        = number
}

variable "enable_ha" {
  description = "Enable PostgreSQL zone-redundant high availability (standby replica in a different availability zone from the primary). Requires a General Purpose or Memory Optimized SKU -- not available on Burstable."
  type        = bool
  default     = true

  validation {
    condition     = !var.enable_ha || length(distinct(var.zones)) != 1
    error_message = "enable_ha = true puts the standby in a second zone, but zones = ${jsonencode(var.zones)} has only one. Set enable_ha = false, or add a zone the subscription can use."
  }
}

variable "zones" {
  description = "AKS's availability zones. The primary is pinned to the first and the HA standby to the next one -- left to Azure, a subscription with a restricted zone set can get an unsupported zone (SkuNotAvailable, a misleading error for a zone placement failure). [] keeps the old behavior: zone \"1\" and standby \"2\" with enable_ha, otherwise Azure's choice."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "geo_redundant_backup_enabled" {
  description = "Copy backups to the paired region, protecting against a full primary-region outage (not just a zone within it, which enable_ha covers). Roughly doubles backup storage cost."
  type        = bool
  default     = true
}

variable "backup_retention_days" {
  description = "Days of point-in-time restore, 7 to 35."
  type        = number
  default     = 7
}

variable "maintenance_window" {
  description = "When Azure may patch the server, in UTC (day_of_week 0 = Sunday). null lets Azure pick."
  type = object({
    day_of_week  = number
    start_hour   = number
    start_minute = number
  })
  default = null
}

variable "delete_lock" {
  description = "Put a CanNotDelete lock on the server."
  type        = bool
  default     = false
}

variable "backend_db_name" {
  description = "Database name for the backend service."
  type        = string
}

variable "backend_db_username" {
  description = "Username for the backend database role."
  type        = string
  sensitive   = true
}

variable "backend_db_password" {
  description = "Password for the backend database role."
  type        = string
  sensitive   = true
}

variable "tags" {
  description = "Tags applied to the PostgreSQL server and related resources."
  type        = map(string)
  default     = {}
}
