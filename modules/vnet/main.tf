# ──────────────────────────────────────────────────────────────────────────
# vnet — the network AKS and PostgreSQL go in.
#
# By default it creates one from the CIDR variables (unchanged from before).
# With var.existing it creates nothing and reads the client's VNet and the two
# subnets they picked instead; the checks that can only be made against the
# real objects (region, custom DNS) are here, the rest in modules/aks and
# scripts/preflight.sh (subnet delegation -- the azurerm_subnet data source
# doesn't expose it).
# ──────────────────────────────────────────────────────────────────────────

locals {
  create = var.existing == null
}

resource "azurerm_virtual_network" "vnet" {
  count               = local.create ? 1 : 0
  name                = "${var.cluster_name}-vnet"
  location            = var.region
  resource_group_name = var.resource_group_name
  address_space       = [var.vnet_cidr]

  tags = var.tags
}
resource "azurerm_subnet" "public_subnet_1" {
  count                = local.create ? 1 : 0
  name                 = "${var.cluster_name}-pub-sub-1a"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.vnet[0].name
  address_prefixes     = [var.pub_sub_1_a_cidr]

  service_endpoints = ["Microsoft.AzureActiveDirectory"]

}
resource "azurerm_route_table" "public_route_table" {
  count               = local.create ? 1 : 0
  name                = "${var.cluster_name}-route-table"
  location            = var.region
  resource_group_name = var.resource_group_name

  tags = var.tags
}

resource "azurerm_route" "public_route" {
  count               = local.create ? 1 : 0
  name                = "default-route"
  resource_group_name = var.resource_group_name
  route_table_name    = azurerm_route_table.public_route_table[0].name
  address_prefix      = "0.0.0.0/0"
  next_hop_type       = "Internet"

}
resource "azurerm_subnet_route_table_association" "public_subnet_route_table_association" {
  count          = local.create ? 1 : 0
  subnet_id      = azurerm_subnet.public_subnet_1[0].id
  route_table_id = azurerm_route_table.public_route_table[0].id

}

#private subnet
resource "azurerm_subnet" "private_subnet_1" {
  count                = local.create ? 1 : 0
  name                 = "${var.cluster_name}-pri-sub-1"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.vnet[0].name
  address_prefixes     = [var.pri_sub_1_cidr]

}

resource "azurerm_subnet" "private_subnet_2" {
  count                = local.create ? 1 : 0
  name                 = "${var.cluster_name}-pri-sub-2"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.vnet[0].name
  address_prefixes     = [var.pri_sub_2_cidr]
  service_endpoints    = ["Microsoft.Storage"]
  delegation {
    name = "fs"
    service_delegation {
      name = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = [
        "Microsoft.Network/virtualNetworks/subnets/join/action",
      ]
    }
  }

}

resource "azurerm_subnet" "private_subnet_3" {
  count                = local.create ? 1 : 0
  name                 = "${var.cluster_name}-pri-sub-3"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.vnet[0].name
  address_prefixes     = [var.pri_sub_3_cidr]
}
resource "azurerm_route_table" "private_route_table" {
  count               = local.create ? 1 : 0
  name                = "${var.cluster_name}-private-route-table"
  location            = var.region
  resource_group_name = var.resource_group_name


  tags = var.tags
}

resource "azurerm_subnet_route_table_association" "private_subnet_route_table_association_1" {
  count          = local.create ? 1 : 0
  subnet_id      = azurerm_subnet.private_subnet_1[0].id
  route_table_id = azurerm_route_table.private_route_table[0].id
}

resource "azurerm_subnet_route_table_association" "private_subnet_route_table_association_2" {
  count          = local.create ? 1 : 0
  subnet_id      = azurerm_subnet.private_subnet_2[0].id
  route_table_id = azurerm_route_table.private_route_table[0].id
}

resource "azurerm_subnet_route_table_association" "private_subnet_route_table_association_3" {
  count          = local.create ? 1 : 0
  subnet_id      = azurerm_subnet.private_subnet_3[0].id
  route_table_id = azurerm_route_table.private_route_table[0].id

}

# ── The client's VNet ───────────────────────────────────────────────────────
# Resource IDs: /subscriptions/<sub>/resourceGroups/<rg>/providers/
# Microsoft.Network/virtualNetworks/<vnet>[/subnets/<subnet>], so element 4
# is the resource group, 8 the VNet and 10 the subnet.
data "azurerm_virtual_network" "existing" {
  count               = local.create ? 0 : 1
  name                = element(split("/", var.existing.vnet_id), 8)
  resource_group_name = element(split("/", var.existing.vnet_id), 4)

  lifecycle {
    postcondition {
      condition     = lower(replace(self.location, " ", "")) == lower(replace(var.region, " ", ""))
      error_message = "network.vnet_id is in ${self.location}, but region is ${var.region}. AKS and PostgreSQL have to be in the VNet's region."
    }
  }
}

data "azurerm_subnet" "aks" {
  count                = local.create ? 0 : 1
  name                 = element(split("/", var.existing.aks_subnet_id), 10)
  virtual_network_name = element(split("/", var.existing.aks_subnet_id), 8)
  resource_group_name  = element(split("/", var.existing.aks_subnet_id), 4)
}

data "azurerm_subnet" "postgres" {
  count                = local.create ? 0 : 1
  name                 = element(split("/", var.existing.postgres_subnet_id), 10)
  virtual_network_name = element(split("/", var.existing.postgres_subnet_id), 8)
  resource_group_name  = element(split("/", var.existing.postgres_subnet_id), 4)
}

# PostgreSQL's private DNS zone is linked to the VNet. With the VNet's own DNS
# servers instead of Azure's, the cluster only resolves the database if those
# servers forward to Azure DNS -- worth a warning, not a failure: plenty of
# client networks do exactly that.
check "vnet_dns_servers" {
  assert {
    condition     = length(try(data.azurerm_virtual_network.existing[0].dns_servers, [])) == 0
    error_message = "network.vnet_id uses its own DNS servers (${join(", ", try(data.azurerm_virtual_network.existing[0].dns_servers, []))}). The cluster can only resolve the PostgreSQL server if they forward *.postgres.database.azure.com to Azure DNS (168.63.129.16)."
  }
}
