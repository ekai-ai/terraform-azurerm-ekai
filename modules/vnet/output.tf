output "vnet_id" {
  value = local.create ? azurerm_virtual_network.vnet[0].id : data.azurerm_virtual_network.existing[0].id
}

output "address_space" {
  description = "The VNet's address ranges -- the cluster's service and pod ranges must not overlap them."
  value       = local.create ? azurerm_virtual_network.vnet[0].address_space : data.azurerm_virtual_network.existing[0].address_space
}

output "aks_subnet_id" {
  value = local.create ? azurerm_subnet.private_subnet_1[0].id : local.create_subnets ? azurerm_subnet.client_aks[0].id : data.azurerm_subnet.aks[0].id
}

output "aks_subnet_prefixes" {
  description = "The AKS subnet's address prefixes, for the size check in modules/aks."
  value       = local.create ? azurerm_subnet.private_subnet_1[0].address_prefixes : local.create_subnets ? azurerm_subnet.client_aks[0].address_prefixes : data.azurerm_subnet.aks[0].address_prefixes
}

output "postgres_subnet_id" {
  value = local.create ? azurerm_subnet.private_subnet_2[0].id : local.create_subnets ? azurerm_subnet.client_postgres[0].id : data.azurerm_subnet.postgres[0].id
}
