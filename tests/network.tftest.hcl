# var.network: the client's own VNet, the plugin mode and the cluster's
# internal ranges. Validations run against the root as in tls.tftest.hcl;
# modules/vnet and modules/aks are planned on their own for the checks that
# need the VNet's region and ranges.

mock_provider "azurerm" {}
mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

override_module {
  target = module.bootstrap
  outputs = {
    resource_group_name   = "ekai-saas-acme"
    region                = "northeurope"
    dns_zone_id           = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.Network/dnsZones/ekai.acme.com"
    dns_zone_name         = "ekai.acme.com"
    dns_zone_name_servers = ["ns1-01.azure-dns.com."]
  }
}

override_module {
  target = module.cluster
  outputs = {
    env_name                    = "acme"
    aks_cluster_name            = "ekai-saas-aks-acme"
    aks_host                    = "https://aks.example.test:443"
    aks_client_certificate      = "Y2VydA=="
    aks_client_key              = "a2V5"
    aks_cluster_ca_certificate  = "Y2E="
    aks_oidc_issuer_url         = "https://oidc.example.test/"
    cert_manager_uami_client_id = "00000000-0000-0000-0000-00000000000c"
    postgres_fqdn               = "ekai-acme-db.postgres.database.azure.com"
    backend_db_username         = "ekai_backend"
    backend_db_password         = "test-password"
    backend_db_name             = "ekai_backend"
    eso_app_client_id           = "00000000-0000-0000-0000-00000000000d"
    eso_principal_id            = "00000000-0000-0000-0000-00000000000e"
    key_vault_id                = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.KeyVault/vaults/ekai-acme-1111111122223"
    key_vault_name              = "ekai-acme-1111111122223"
    key_vault_uri               = "https://ekai-acme-1111111122223.vault.azure.net/"
    tenant_id                   = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    vnet_id                     = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
    aks_subnet_id               = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    postgres_subnet_id          = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    acr_id                      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.ContainerRegistry/registries/ekaiacme"
    acr_name                    = "ekaiacme"
    acr_login_server            = "ekaiacme.azurecr.io"
    ecr_mirror_base_url         = "ekaiacme.azurecr.io/ekai-acme-mirror"
    ecr_mirror_pull_username    = "ekai-acme-mirror-pull"
    ecr_mirror_pull_password    = "test-password"
    ecr_mirror_job = {
      acr_name           = "ekaiacme"
      prefix             = "ekai-acme-mirror"
      client_id          = "00000000-0000-0000-0000-00000000000f"
      namespace          = "ecr-mirror"
      service_account    = "ecr-mirror"
      image_repositories = ["ekai/ekai-backend"]
      chart_repositories = ["ekai-helm/ekai-saas"]
    }
  }
}

variables {
  subscription_id     = "11111111-2222-3333-4444-555555555555"
  region              = "northeurope"
  env_name            = "acme"
  resource_group_name = "ekai-saas-acme"
  dns_zone            = "ekai.acme.com"
  acme_email          = "ops@acme.com"
}

# ── var.network's validations ────────────────────────────────────────────────

run "client_vnet" {
  command = plan

  variables {
    network = {
      vnet_id            = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
      plugin_mode        = "overlay"
      service_cidr       = "10.250.0.0/16"
      dns_service_ip     = "10.250.0.10"
    }
  }
}

# Subnets created in the client's VNet from two ranges.

run "client_vnet_new_subnets" {
  command = plan

  variables {
    network = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "10.20.32.0/22"
      postgres_subnet_cidr = "10.20.36.0/24"
    }
  }
}

run "new_subnets_need_both_ranges" {
  command = plan

  variables {
    network = {
      vnet_id         = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr = "10.20.32.0/22"
    }
  }

  expect_failures = [var.network]
}

run "new_subnets_or_existing_not_both" {
  command = plan

  variables {
    network = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id        = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_cidr = "10.20.36.0/24"
      aks_subnet_cidr      = "10.20.32.0/22"
    }
  }

  expect_failures = [var.network]
}

run "new_subnets_need_the_vnet" {
  command = plan

  variables {
    network = {
      aks_subnet_cidr      = "10.20.32.0/22"
      postgres_subnet_cidr = "10.20.36.0/24"
    }
  }

  expect_failures = [var.network]
}

run "new_subnets_must_not_overlap" {
  command = plan

  variables {
    network = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "10.20.32.0/22"
      postgres_subnet_cidr = "10.20.33.0/24"
    }
  }

  expect_failures = [var.network]
}

run "new_subnets_network_address" {
  command = plan

  variables {
    network = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "10.20.33.0/22"
      postgres_subnet_cidr = "10.20.36.0/24"
    }
  }

  expect_failures = [var.network]
}

run "new_postgres_subnet_at_least_28" {
  command = plan

  variables {
    network = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "10.20.32.0/22"
      postgres_subnet_cidr = "10.20.36.0/29"
    }
  }

  expect_failures = [var.network]
}

run "new_subnets_ipv4_only" {
  command = plan

  variables {
    network = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "fd00:0:0:1::/64"
      postgres_subnet_cidr = "10.20.36.0/24"
    }
  }

  expect_failures = [var.network]
}

# Overlay's 63-character label limit applies to the created <cluster_name>-nodes.
run "new_subnets_overlay_long_cluster_name" {
  command = plan

  variables {
    cluster_name = "ekai-saas-aks-a-very-long-cluster-name-that-goes-on-and-on-xyz"
    network = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "10.20.32.0/22"
      postgres_subnet_cidr = "10.20.36.0/24"
      plugin_mode          = "overlay"
    }
  }

  expect_failures = [var.network]
}

run "new_subnets_overlay_default_cluster_name" {
  command = plan

  variables {
    network = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "10.20.32.0/22"
      postgres_subnet_cidr = "10.20.36.0/24"
      plugin_mode          = "overlay"
    }
  }
}

run "client_vnet_in_another_subscription" {
  command = plan

  variables {
    network = {
      vnet_id            = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id      = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    }
  }

  expect_failures = [var.network]
}

run "vnet_id_must_be_a_vnet" {
  command = plan

  variables {
    network = {
      vnet_id            = "corp-vnet"
      aks_subnet_id      = "corp-vnet/subnets/aks"
      postgres_subnet_id = "corp-vnet/subnets/postgres"
    }
  }

  expect_failures = [var.network]
}

run "vnet_needs_both_subnets" {
  command = plan

  variables {
    network = {
      vnet_id       = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    }
  }

  expect_failures = [var.network]
}

run "subnets_need_their_vnet" {
  command = plan

  variables {
    network = {
      aks_subnet_id      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    }
  }

  expect_failures = [var.network]
}

run "subnets_must_be_in_the_vnet" {
  command = plan

  variables {
    network = {
      vnet_id            = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/other-vnet/subnets/aks"
      postgres_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    }
  }

  expect_failures = [var.network]
}

run "subnets_must_differ" {
  command = plan

  variables {
    network = {
      vnet_id            = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/shared"
      postgres_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/Shared"
    }
  }

  expect_failures = [var.network]
}

run "client_postgres_dns_zone_in_another_subscription" {
  command = plan

  variables {
    network = {
      vnet_id                      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id                = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id           = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
      postgres_private_dns_zone_id = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/hub-dns/providers/Microsoft.Network/privateDnsZones/privatelink.postgres.database.azure.com"
    }
  }
}

run "postgres_dns_zone_must_be_a_postgres_zone" {
  command = plan

  variables {
    network = {
      vnet_id                      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id                = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id           = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
      postgres_private_dns_zone_id = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/hub-dns/providers/Microsoft.Network/privateDnsZones/privatelink.example.com"
    }
  }

  expect_failures = [var.network]
}

run "postgres_dns_zone_must_be_a_private_dns_zone" {
  command = plan

  variables {
    network = {
      vnet_id                      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id                = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id           = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
      postgres_private_dns_zone_id = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/hub-dns/providers/Microsoft.Network/dnsZones/privatelink.postgres.database.azure.com"
    }
  }

  expect_failures = [var.network]
}

run "postgres_dns_zone_needs_the_client_vnet" {
  command = plan

  variables {
    network = {
      postgres_private_dns_zone_id = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/hub-dns/providers/Microsoft.Network/privateDnsZones/privatelink.postgres.database.azure.com"
    }
  }

  expect_failures = [var.network]
}

run "unknown_plugin_mode_rejected" {
  command = plan

  variables {
    network = { plugin_mode = "kubenet" }
  }

  expect_failures = [var.network]
}

run "dns_service_ip_inside_service_cidr" {
  command = plan

  variables {
    network = { service_cidr = "10.1.0.0/16", dns_service_ip = "10.2.0.10" }
  }

  expect_failures = [var.network]
}

run "dns_service_ip_not_the_first_addresses" {
  command = plan

  variables {
    network = { service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.1" }
  }

  expect_failures = [var.network]
}

run "overlay_pod_cidr_apart_from_service_cidr" {
  command = plan

  variables {
    network = { plugin_mode = "overlay", pod_cidr = "10.0.0.0/8", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  expect_failures = [var.network]
}

run "service_cidr_too_big" {
  command = plan

  variables {
    network = { service_cidr = "10.0.0.0/12", dns_service_ip = "10.0.0.10" }
  }

  expect_failures = [var.network]
}

run "service_cidr_too_small" {
  command = plan

  variables {
    network = { service_cidr = "10.1.0.0/29", dns_service_ip = "10.1.0.5" }
  }

  expect_failures = [var.network]
}

run "overlay_pod_cidr_smaller_than_a_node" {
  command = plan

  variables {
    network = { plugin_mode = "overlay", pod_cidr = "10.244.0.0/25" }
  }

  expect_failures = [var.network]
}

run "overlay_names_too_long" {
  command = plan

  variables {
    network = {
      vnet_id            = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/ssssssssssssssssssssssssssssssssssssssssssssssssssssssssssssssss"
      postgres_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
      plugin_mode        = "overlay"
    }
  }

  expect_failures = [var.network]
}

# ── modules/vnet ─────────────────────────────────────────────────────────────

run "vnet_created_by_default" {
  command = plan

  module {
    source = "./modules/vnet"
  }

  variables {
    region              = "northeurope"
    resource_group_name = "ekai-saas-acme"
    cluster_name        = "ekai-saas-aks-acme"
    vnet_cidr           = "10.0.0.0/16"
    pub_sub_1_a_cidr    = "10.0.0.0/22"
    pri_sub_1_cidr      = "10.0.4.0/22"
    pri_sub_2_cidr      = "10.0.8.0/22"
    pri_sub_3_cidr      = "10.0.16.0/22"
  }

  assert {
    condition     = length(azurerm_virtual_network.vnet) == 1 && length(azurerm_subnet.private_subnet_1) == 1 && length(azurerm_subnet.private_subnet_2) == 1
    error_message = "Without network.vnet_id the module should create the VNet and its subnets, as before."
  }

  assert {
    condition     = toset(output.address_space) == toset(["10.0.0.0/16"]) && toset(output.aks_subnet_prefixes) == toset(["10.0.4.0/22"])
    error_message = "The AKS checks should get the created VNet's and subnet's ranges."
  }
}

run "vnet_client_vnet_creates_nothing" {
  command = plan

  module {
    source = "./modules/vnet"
  }

  variables {
    region              = "northeurope"
    resource_group_name = "ekai-saas-acme"
    cluster_name        = "ekai-saas-aks-acme"
    vnet_cidr           = "10.0.0.0/16"
    pub_sub_1_a_cidr    = "10.0.0.0/22"
    pri_sub_1_cidr      = "10.0.4.0/22"
    pri_sub_2_cidr      = "10.0.8.0/22"
    pri_sub_3_cidr      = "10.0.16.0/22"
    existing = {
      vnet_id            = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    }
  }

  override_data {
    target = data.azurerm_virtual_network.existing[0]
    values = {
      id            = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      location      = "North Europe"
      address_space = ["10.20.0.0/16"]
      dns_servers   = []
    }
  }

  override_data {
    target = data.azurerm_subnet.aks[0]
    values = {
      id               = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      address_prefixes = ["10.20.0.0/22"]
    }
  }

  override_data {
    target = data.azurerm_subnet.postgres[0]
    values = {
      id               = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
      address_prefixes = ["10.20.4.0/28"]
    }
  }

  assert {
    condition = alltrue([
      length(azurerm_virtual_network.vnet) == 0,
      length(azurerm_subnet.public_subnet_1) == 0,
      length(azurerm_subnet.private_subnet_1) == 0,
      length(azurerm_subnet.private_subnet_2) == 0,
      length(azurerm_subnet.private_subnet_3) == 0,
      length(azurerm_route_table.public_route_table) == 0,
      length(azurerm_route_table.private_route_table) == 0,
    ])
    error_message = "With the client's VNet the module should create nothing."
  }

  assert {
    condition     = data.azurerm_subnet.aks[0].name == "aks" && data.azurerm_subnet.aks[0].virtual_network_name == "corp-vnet" && data.azurerm_subnet.aks[0].resource_group_name == "corp-network"
    error_message = "The AKS subnet should be looked up by the name, VNet and resource group in network.aks_subnet_id."
  }

  assert {
    condition = alltrue([
      output.vnet_id == var.existing.vnet_id,
      output.aks_subnet_id == var.existing.aks_subnet_id,
      output.postgres_subnet_id == var.existing.postgres_subnet_id,
      toset(output.address_space) == toset(["10.20.0.0/16"]),
      toset(output.aks_subnet_prefixes) == toset(["10.20.0.0/22"]),
    ])
    error_message = "The outputs should be the client's VNet and subnets."
  }
}

run "vnet_client_vnet_new_subnets" {
  command = plan

  module {
    source = "./modules/vnet"
  }

  variables {
    region              = "northeurope"
    resource_group_name = "ekai-saas-acme"
    cluster_name        = "ekai-saas-aks-acme"
    vnet_cidr           = "10.0.0.0/16"
    pub_sub_1_a_cidr    = "10.0.0.0/22"
    pri_sub_1_cidr      = "10.0.4.0/22"
    pri_sub_2_cidr      = "10.0.8.0/22"
    pri_sub_3_cidr      = "10.0.16.0/22"
    existing = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "10.20.32.0/22"
      postgres_subnet_cidr = "10.30.0.0/28"
    }
  }

  override_data {
    target = data.azurerm_virtual_network.existing[0]
    values = {
      id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      name                = "corp-vnet"
      resource_group_name = "corp-network"
      location            = "North Europe"
      address_space       = ["10.20.0.0/16", "10.30.0.0/24"]
      dns_servers         = []
    }
  }

  assert {
    condition = alltrue([
      length(azurerm_virtual_network.vnet) == 0,
      length(azurerm_subnet.private_subnet_1) == 0,
      length(data.azurerm_subnet.aks) == 0,
      length(data.azurerm_subnet.postgres) == 0,
    ])
    error_message = "With ranges for the client's VNet the module should create no VNet and look up no subnets."
  }

  assert {
    condition = alltrue([
      azurerm_subnet.client_aks[0].name == "ekai-saas-aks-acme-nodes",
      azurerm_subnet.client_aks[0].virtual_network_name == "corp-vnet",
      azurerm_subnet.client_aks[0].resource_group_name == "corp-network",
      azurerm_subnet.client_postgres[0].name == "ekai-saas-aks-acme-postgres",
      azurerm_subnet.client_postgres[0].resource_group_name == "corp-network",
      azurerm_subnet.client_postgres[0].delegation[0].service_delegation[0].name == "Microsoft.DBforPostgreSQL/flexibleServers",
    ])
    error_message = "The two subnets should be created in the client's VNet and resource group, PostgreSQL's delegated."
  }

  assert {
    condition     = output.vnet_id == var.existing.vnet_id && toset(output.aks_subnet_prefixes) == toset(["10.20.32.0/22"])
    error_message = "The outputs should be the client's VNet and the created AKS subnet's range."
  }
}

run "vnet_new_subnet_outside_the_vnet" {
  command = plan

  module {
    source = "./modules/vnet"
  }

  variables {
    region              = "northeurope"
    resource_group_name = "ekai-saas-acme"
    cluster_name        = "ekai-saas-aks-acme"
    vnet_cidr           = "10.0.0.0/16"
    pub_sub_1_a_cidr    = "10.0.0.0/22"
    pri_sub_1_cidr      = "10.0.4.0/22"
    pri_sub_2_cidr      = "10.0.8.0/22"
    pri_sub_3_cidr      = "10.0.16.0/22"
    existing = {
      vnet_id              = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_cidr      = "10.21.0.0/22"
      postgres_subnet_cidr = "10.20.36.0/24"
    }
  }

  override_data {
    target = data.azurerm_virtual_network.existing[0]
    values = {
      id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      name                = "corp-vnet"
      resource_group_name = "corp-network"
      location            = "North Europe"
      address_space       = ["10.20.0.0/16", "10.30.0.0/24"]
      dns_servers         = []
    }
  }

  expect_failures = [azurerm_subnet.client_aks]
}

run "vnet_client_vnet_in_another_region" {
  command = plan

  module {
    source = "./modules/vnet"
  }

  variables {
    region              = "northeurope"
    resource_group_name = "ekai-saas-acme"
    cluster_name        = "ekai-saas-aks-acme"
    vnet_cidr           = "10.0.0.0/16"
    pub_sub_1_a_cidr    = "10.0.0.0/22"
    pri_sub_1_cidr      = "10.0.4.0/22"
    pri_sub_2_cidr      = "10.0.8.0/22"
    pri_sub_3_cidr      = "10.0.16.0/22"
    existing = {
      vnet_id            = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    }
  }

  override_data {
    target = data.azurerm_virtual_network.existing[0]
    values = {
      location      = "westeurope"
      address_space = ["10.20.0.0/16"]
      dns_servers   = []
    }
  }

  expect_failures = [data.azurerm_virtual_network.existing]
}

run "vnet_client_vnet_custom_dns_warns" {
  command = plan

  module {
    source = "./modules/vnet"
  }

  variables {
    region              = "northeurope"
    resource_group_name = "ekai-saas-acme"
    cluster_name        = "ekai-saas-aks-acme"
    vnet_cidr           = "10.0.0.0/16"
    pub_sub_1_a_cidr    = "10.0.0.0/22"
    pri_sub_1_cidr      = "10.0.4.0/22"
    pri_sub_2_cidr      = "10.0.8.0/22"
    pri_sub_3_cidr      = "10.0.16.0/22"
    existing = {
      vnet_id            = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
      aks_subnet_id      = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
      postgres_subnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    }
  }

  override_data {
    target = data.azurerm_virtual_network.existing[0]
    values = {
      location      = "northeurope"
      address_space = ["10.20.0.0/16"]
      dns_servers   = ["10.20.0.4"]
    }
  }

  expect_failures = [check.vnet_dns_servers]
}

# ── modules/aks ──────────────────────────────────────────────────────────────
# Defaults for these runs: a client's /22 for AKS, classic Azure CNI, the
# default service range, and node pools of at most 3 (system) and 6 (apps) --
# 3 + 2 + 6 + 3 = 14 nodes with upgrade surge, 434 addresses at 31 each.

run "aks_client_subnet_gets_its_own_identity" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["10.20.0.0/22"]
    vnet_address_space         = ["10.20.0.0/16"]
    byo_vnet                   = true
    network                    = { plugin_mode = "", pod_cidr = "10.244.0.0/16", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  assert {
    condition     = azurerm_kubernetes_cluster.aks.identity[0].type == "UserAssigned" && length(azurerm_user_assigned_identity.control_plane) == 1
    error_message = "A cluster in the client's subnet should get its own user-assigned identity."
  }

  assert {
    condition     = azurerm_role_assignment.control_plane_subnet[0].role_definition_name == "Network Contributor" && azurerm_role_assignment.control_plane_subnet[0].scope == var.subnet_id
    error_message = "The cluster's identity should get Network Contributor on the AKS subnet, nothing wider."
  }

  assert {
    condition     = azurerm_kubernetes_cluster.aks.network_profile[0].network_plugin_mode == null
    error_message = "Classic Azure CNI shouldn't set a plugin mode."
  }
}

run "aks_own_vnet_keeps_the_system_identity" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.Network/virtualNetworks/ekai-saas-aks-acme-vnet/subnets/ekai-saas-aks-acme-pri-sub-1"
    subnet_prefixes            = ["10.0.4.0/22"]
    vnet_address_space         = ["10.0.0.0/16"]
    byo_vnet                   = false
    network                    = { plugin_mode = "", pod_cidr = "10.244.0.0/16", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  assert {
    condition     = azurerm_kubernetes_cluster.aks.identity[0].type == "SystemAssigned" && length(azurerm_user_assigned_identity.control_plane) == 0 && length(azurerm_role_assignment.control_plane_subnet) == 0
    error_message = "In the VNet this repo creates, the cluster should keep its system-assigned identity, as before."
  }
}

run "aks_client_subnet_too_small" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["10.20.0.0/24"]
    vnet_address_space         = ["10.20.0.0/16"]
    byo_vnet                   = true
    network                    = { plugin_mode = "", pod_cidr = "10.244.0.0/16", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  expect_failures = [azurerm_kubernetes_cluster.aks]
}

run "aks_overlay_needs_an_address_per_node_only" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["10.20.0.0/27"]
    vnet_address_space         = ["10.20.0.0/16"]
    byo_vnet                   = true
    network                    = { plugin_mode = "overlay", pod_cidr = "10.244.0.0/16", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  assert {
    condition     = azurerm_kubernetes_cluster.aks.network_profile[0].network_plugin_mode == "overlay" && azurerm_kubernetes_cluster.aks.network_profile[0].pod_cidr == "10.244.0.0/16"
    error_message = "Overlay should set the plugin mode and the pod range."
  }
}

run "aks_service_cidr_inside_the_vnet" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["10.20.0.0/22"]
    vnet_address_space         = ["10.0.0.0/8"]
    byo_vnet                   = true
    network                    = { plugin_mode = "", pod_cidr = "10.244.0.0/16", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  expect_failures = [azurerm_kubernetes_cluster.aks]
}

run "aks_overlay_pod_cidr_inside_the_vnet" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["10.244.0.0/24"]
    vnet_address_space         = ["10.244.0.0/16"]
    byo_vnet                   = true
    network                    = { plugin_mode = "overlay", pod_cidr = "10.244.0.0/16", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  expect_failures = [azurerm_kubernetes_cluster.aks]
}

run "aks_service_cidr_in_a_reserved_range" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["10.20.0.0/22"]
    vnet_address_space         = ["10.20.0.0/16"]
    byo_vnet                   = true
    network                    = { plugin_mode = "", pod_cidr = "10.244.0.0/16", service_cidr = "172.30.0.0/16", dns_service_ip = "172.30.0.10" }
  }

  expect_failures = [azurerm_kubernetes_cluster.aks]
}

run "aks_vnet_in_a_reserved_range" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["172.16.0.0/22"]
    vnet_address_space         = ["172.16.0.0/12"]
    byo_vnet                   = true
    network                    = { plugin_mode = "", pod_cidr = "10.244.0.0/16", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  expect_failures = [azurerm_kubernetes_cluster.aks]
}

run "aks_overlay_pod_cidr_too_small_for_the_nodes" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["10.20.0.0/24"]
    vnet_address_space         = ["10.20.0.0/16"]
    byo_vnet                   = true
    network                    = { plugin_mode = "overlay", pod_cidr = "10.244.0.0/22", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  expect_failures = [azurerm_kubernetes_cluster.aks]
}

run "aks_dual_stack_subnet_is_sized_by_its_ipv4_range" {
  command = plan

  module {
    source = "./modules/aks"
  }

  variables {
    cluster_name               = "ekai-saas-aks-acme"
    region                     = "northeurope"
    resource_group_name        = "ekai-saas-acme"
    env_name                   = "acme"
    vm_size                    = "Standard_D4s_v5"
    app_vm_size                = "Standard_D4s_v5"
    app_node_pool_min_count    = 2
    app_node_pool_max_count    = 6
    log_analytics_workspace_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.OperationalInsights/workspaces/ekai-acme"
    cert_manager_enabled       = false
    subnet_id                  = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/aks"
    subnet_prefixes            = ["fd12:3456:789a::/64", "10.20.0.0/27"]
    vnet_address_space         = ["10.20.0.0/16"]
    byo_vnet                   = true
    network                    = { plugin_mode = "overlay", pod_cidr = "10.244.0.0/16", service_cidr = "10.1.0.0/16", dns_service_ip = "10.1.0.10" }
  }

  assert {
    condition     = azurerm_kubernetes_cluster.aks.network_profile[0].network_plugin_mode == "overlay"
    error_message = "A dual-stack subnet with its IPv6 range first should be sized by its IPv4 range, which is big enough."
  }
}

# ── modules/postgresql_server ────────────────────────────────────────────────

run "postgres_creates_and_links_its_dns_zone_by_default" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    region                              = "northeurope"
    resource_group_name                 = "ekai-saas-acme"
    env_name                            = "acme"
    subnet_id                           = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    vnet_id                             = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
    postgresql_version                  = "16"
    postgres_flexible_server_sku_name   = "GP_Standard_D2ds_v5"
    postgres_flexible_server_storage_mb = 32768
    backend_db_name                     = "ekai_backend"
    backend_db_username                 = "ekai_backend"
    backend_db_password                 = "test-password"
  }

  assert {
    condition     = length(azurerm_private_dns_zone.ekai-db) == 1 && azurerm_private_dns_zone.ekai-db[0].name == "ekai-acme.postgres.database.azure.com"
    error_message = "Without a zone of the client's, the server's zone should be created here."
  }

  assert {
    condition     = length(azurerm_private_dns_zone_virtual_network_link.ekai) == 1 && azurerm_private_dns_zone_virtual_network_link.ekai[0].virtual_network_id == var.vnet_id
    error_message = "The zone created here should be linked to the VNet."
  }
}

run "postgres_uses_the_client_dns_zone" {
  command = plan

  module {
    source = "./modules/postgresql_server"
  }

  variables {
    region                              = "northeurope"
    resource_group_name                 = "ekai-saas-acme"
    env_name                            = "acme"
    subnet_id                           = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet/subnets/postgres"
    vnet_id                             = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/corp-network/providers/Microsoft.Network/virtualNetworks/corp-vnet"
    postgresql_version                  = "16"
    postgres_flexible_server_sku_name   = "GP_Standard_D2ds_v5"
    postgres_flexible_server_storage_mb = 32768
    backend_db_name                     = "ekai_backend"
    backend_db_username                 = "ekai_backend"
    backend_db_password                 = "test-password"
    private_dns_zone_id                 = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/hub-dns/providers/Microsoft.Network/privateDnsZones/privatelink.postgres.database.azure.com"
  }

  assert {
    condition     = length(azurerm_private_dns_zone.ekai-db) == 0 && length(azurerm_private_dns_zone_virtual_network_link.ekai) == 0
    error_message = "With the client's zone, no zone or VNet link should be created."
  }

  assert {
    condition     = azurerm_postgresql_flexible_server.ekai-db.private_dns_zone_id == var.private_dns_zone_id
    error_message = "The server should use the client's zone."
  }
}
