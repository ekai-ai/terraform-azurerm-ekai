# The primary goes in the first of AKS's zones and the HA standby in the next
# one, so both land in zones the subscription can use. With no zones ("1",
# "2") as before; the default ["1", "2", "3"] gives the same.
locals {
  primary_zone = length(var.zones) > 0 ? var.zones[0] : (var.enable_ha ? "1" : null)
  standby_zone = length(var.zones) > 0 ? try([for z in var.zones : z if z != var.zones[0]][0], null) : "2"
}



# Skipped when the client brings their own zone (network.postgres_private_dns_zone_id).
resource "azurerm_private_dns_zone" "ekai-db" {
  count               = var.private_dns_zone_id == null ? 1 : 0
  name                = "ekai-${var.env_name}.postgres.database.azure.com"
  resource_group_name = var.resource_group_name

  tags = var.tags
}
resource "azurerm_private_dns_zone_virtual_network_link" "ekai" {
  count                 = var.private_dns_zone_id == null ? 1 : 0
  name                  = "ekaiVnetZone.com"
  private_dns_zone_name = azurerm_private_dns_zone.ekai-db[0].name
  virtual_network_id    = var.vnet_id
  resource_group_name   = var.resource_group_name
  tags                  = var.tags

}
resource "azurerm_postgresql_flexible_server" "ekai-db" {
  # env_name keeps two envs in one region from colliding on the name.
  name     = "ekai-${var.env_name}-db-${var.region}"
  location = var.region

  resource_group_name = var.resource_group_name
  delegated_subnet_id = var.subnet_id
  private_dns_zone_id = var.private_dns_zone_id != null ? var.private_dns_zone_id : azurerm_private_dns_zone.ekai-db[0].id
  sku_name            = var.postgres_flexible_server_sku_name
  # Left null on a subscription with restricted zones, Azure can pick an
  # unsupported zone and fail with a misleading "SkuNotAvailable".
  zone = local.primary_zone
  # ZoneRedundant puts the standby in another zone, so it survives a zone
  # outage. Burstable SKUs support no HA mode: enable_ha needs a non-Burstable SKU.
  dynamic "high_availability" {
    for_each = var.enable_ha ? [1] : []
    content {
      mode                      = "ZoneRedundant"
      standby_availability_zone = local.standby_zone
    }
  }
  storage_mb            = var.postgres_flexible_server_storage_mb
  backup_retention_days = var.backup_retention_days
  # Cross-region backup copies; roughly doubles backup storage cost.
  geo_redundant_backup_enabled = var.geo_redundant_backup_enabled
  auto_grow_enabled            = true
  administrator_login          = var.backend_db_username
  administrator_password       = var.backend_db_password
  version                      = var.postgresql_version

  public_network_access_enabled = false

  # Without a block Azure picks the window itself.
  dynamic "maintenance_window" {
    for_each = var.maintenance_window == null ? [] : [var.maintenance_window]
    content {
      day_of_week  = maintenance_window.value.day_of_week
      start_hour   = maintenance_window.value.start_hour
      start_minute = maintenance_window.value.start_minute
    }
  }

  tags = var.tags

  # Azure won't change the zone independently of the standby's ("zone can
  # only be changed when exchanged with..."), so keep whatever it picked.
  # The standby's zone is set once too: moving it on an existing server
  # turns HA off and on again, and a failover swaps the two zones anyway.
  lifecycle {
    ignore_changes = [zone, high_availability[0].standby_availability_zone]
  }

  # Azure needs the zone's VNet link to exist before it provisions a
  # delegated-subnet server; Terraform has no implicit edge to it.
  depends_on = [azurerm_private_dns_zone_virtual_network_link.ekai]
}
# Stops the server being deleted by hand in Azure. A lock on the server covers
# its databases too, so it's created after the database and removed before it
# on destroy (self-deploy-destroy.sh refuses while delete_lock is on anyway).
resource "azurerm_management_lock" "ekai-db" {
  count      = var.delete_lock ? 1 : 0
  name       = "ekai-${var.env_name}-db-delete-lock"
  scope      = azurerm_postgresql_flexible_server.ekai-db.id
  lock_level = "CanNotDelete"
  notes      = "Ekai's database. Set postgres.delete_lock = false and re-run self-deploy.sh before deleting it."

  depends_on = [azurerm_postgresql_flexible_server_database.ekai-database]
}

resource "azurerm_postgresql_flexible_server_database" "ekai-database" {
  name      = var.backend_db_name
  server_id = azurerm_postgresql_flexible_server.ekai-db.id
  collation = "en_US.utf8"
  charset   = "utf8"

}
moved {
  from = azurerm_private_dns_zone.ekai-db
  to   = azurerm_private_dns_zone.ekai-db[0]
}

moved {
  from = azurerm_private_dns_zone_virtual_network_link.ekai
  to   = azurerm_private_dns_zone_virtual_network_link.ekai[0]
}
