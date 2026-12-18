# An existing server keeps its standby zone when zones changes, and HA turned
# on later still gets a standby zone from zones.

mock_provider "azurerm" {
  mock_resource "azurerm_private_dns_zone" {
    defaults = {
      id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.Network/privateDnsZones/ekai-acme.postgres.database.azure.com"
    }
  }
  mock_resource "azurerm_postgresql_flexible_server" {
    defaults = {
      id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.DBforPostgreSQL/flexibleServers/ekai-acme-db-northeurope"
    }
  }
}

variables {
  resource_group_name                 = "ekai-saas-acme"
  region                              = "northeurope"
  env_name                            = "acme"
  subnet_id                           = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.Network/virtualNetworks/ekai-vnet/subnets/postgres"
  vnet_id                             = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.Network/virtualNetworks/ekai-vnet"
  postgresql_version                  = "15"
  postgres_flexible_server_sku_name   = "GP_Standard_D2s_v3"
  postgres_flexible_server_storage_mb = 65536
  backend_db_name                     = "ekai_backend"
  backend_db_username                 = "ekai_backend"
  backend_db_password                 = "test-password"
}

run "existing_server_with_standby_2" {
  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones = ["1", "2", "3"]
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.high_availability[0].standby_availability_zone == "2"
    error_message = "Default zones should give standby 2."
  }
}

run "zones_changed_standby_kept" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones = ["1", "3"]
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.high_availability[0].standby_availability_zone == "2"
    error_message = "Changing zones must not move an existing server's standby."
  }
}

run "existing_server_without_ha" {
  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones     = ["1", "3"]
    enable_ha = false
  }
}

run "ha_turned_on_later_gets_a_zone" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones     = ["1", "3"]
    enable_ha = true
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.high_availability[0].standby_availability_zone == "3"
    error_message = "HA turned on later should still take its standby zone from zones."
  }
}
