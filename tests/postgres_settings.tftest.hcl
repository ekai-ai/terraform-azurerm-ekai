# PostgreSQL backup retention, maintenance window and delete lock:
# modules/postgresql_server on its own, and the root's validations of the
# postgres setting.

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

override_module {
  target = module.platform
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


# Defaults are what existing installs already have: 7 days, Azure's window,
# no lock.
run "defaults_unchanged" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.backup_retention_days == 7 && length(azurerm_postgresql_flexible_server.ekai-db.maintenance_window) == 0 && length(azurerm_management_lock.ekai-db) == 0
    error_message = "Defaults should keep 7 days of backups, no maintenance window and no lock."
  }
}

run "settings_applied" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    backup_retention_days = 35
    maintenance_window    = { day_of_week = 0, start_hour = 2, start_minute = 30 }
    delete_lock           = true
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.backup_retention_days == 35
    error_message = "backup_retention_days should reach the server."
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.maintenance_window[0].day_of_week == 0 && azurerm_postgresql_flexible_server.ekai-db.maintenance_window[0].start_hour == 2 && azurerm_postgresql_flexible_server.ekai-db.maintenance_window[0].start_minute == 30
    error_message = "maintenance_window should reach the server."
  }

  assert {
    condition     = azurerm_management_lock.ekai-db[0].lock_level == "CanNotDelete" && azurerm_management_lock.ekai-db[0].name == "ekai-acme-db-delete-lock"
    error_message = "delete_lock should add a CanNotDelete lock named like postgres_lock_name in scripts/lib/azure.sh."
  }
}

run "root_accepts_settings" {
  command = plan

  variables {
    subscription_id = "11111111-2222-3333-4444-555555555555"
    dns_zone        = "ekai.acme.com"
    acme_email      = "ops@acme.com"
    postgres = {
      backup_retention_days = 14
      maintenance_window    = { day_of_week = 6, start_hour = 23 }
      delete_lock           = true
    }
  }
}

run "retention_below_azure_minimum" {
  command = plan

  variables {
    subscription_id = "11111111-2222-3333-4444-555555555555"
    dns_zone        = "ekai.acme.com"
    acme_email      = "ops@acme.com"
    postgres        = { backup_retention_days = 3 }
  }

  expect_failures = [var.postgres]
}

run "retention_above_azure_maximum" {
  command = plan

  variables {
    subscription_id = "11111111-2222-3333-4444-555555555555"
    dns_zone        = "ekai.acme.com"
    acme_email      = "ops@acme.com"
    postgres        = { backup_retention_days = 36 }
  }

  expect_failures = [var.postgres]
}

run "maintenance_hour_out_of_range" {
  command = plan

  variables {
    subscription_id = "11111111-2222-3333-4444-555555555555"
    dns_zone        = "ekai.acme.com"
    acme_email      = "ops@acme.com"
    postgres        = { maintenance_window = { day_of_week = 7, start_hour = 24 } }
  }

  expect_failures = [var.postgres]
}
