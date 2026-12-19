# Which zones the PostgreSQL server and its HA standby go in, from AKS's
# zones: modules/postgresql_server on its own, and the root's check that HA
# has a second zone.

mock_provider "azurerm" {}
mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

# Only the root's variable validations matter here.
override_module {
  target = module.bootstrap
}

override_module {
  target = module.cluster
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

# Existing installs on the default zones keep primary "1" and standby "2".
run "default_zones_unchanged" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones = ["1", "2", "3"]
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.zone == "1" && azurerm_postgresql_flexible_server.ekai-db.high_availability[0].standby_availability_zone == "2"
    error_message = "Default zones should give primary 1 and standby 2."
  }
}

run "no_zones_keeps_the_old_placement" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones = []
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.zone == "1" && azurerm_postgresql_flexible_server.ekai-db.high_availability[0].standby_availability_zone == "2"
    error_message = "With no zones, HA should keep primary 1 and standby 2."
  }
}

run "restricted_zones_follow_aks" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones = ["3", "1"]
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.zone == "3" && azurerm_postgresql_flexible_server.ekai-db.high_availability[0].standby_availability_zone == "1"
    error_message = "Primary and standby should be the first two zones."
  }
}

run "single_zone_without_ha" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones     = ["1"]
    enable_ha = false
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.zone == "1" && length(azurerm_postgresql_flexible_server.ekai-db.high_availability) == 0
    error_message = "zones [\"1\"] without HA should pin the primary to zone 1."
  }
}

run "single_zone_with_ha_rejected_by_module" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    zones = ["1"]
  }

  expect_failures = [var.enable_ha]
}

run "single_zone_with_ha_rejected_by_root" {
  command = plan

  variables {
    subscription_id = "11111111-2222-3333-4444-555555555555"
    dns_zone        = "ekai.acme.com"
    acme_email      = "ops@acme.com"
    zones           = ["1"]
  }

  expect_failures = [var.enable_ha]
}
