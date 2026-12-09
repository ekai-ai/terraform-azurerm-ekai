# Installs from v0.1.x created all of these without count. Without these
# blocks, adding count would make Terraform destroy and recreate the VNet --
# and with it the cluster and the database. Safe to delete once every install
# has applied a version with them.

moved {
  from = azurerm_virtual_network.vnet
  to   = azurerm_virtual_network.vnet[0]
}

moved {
  from = azurerm_subnet.public_subnet_1
  to   = azurerm_subnet.public_subnet_1[0]
}

moved {
  from = azurerm_route_table.public_route_table
  to   = azurerm_route_table.public_route_table[0]
}

moved {
  from = azurerm_route.public_route
  to   = azurerm_route.public_route[0]
}

moved {
  from = azurerm_subnet_route_table_association.public_subnet_route_table_association
  to   = azurerm_subnet_route_table_association.public_subnet_route_table_association[0]
}

moved {
  from = azurerm_subnet.private_subnet_1
  to   = azurerm_subnet.private_subnet_1[0]
}

moved {
  from = azurerm_subnet.private_subnet_2
  to   = azurerm_subnet.private_subnet_2[0]
}

moved {
  from = azurerm_subnet.private_subnet_3
  to   = azurerm_subnet.private_subnet_3[0]
}

moved {
  from = azurerm_route_table.private_route_table
  to   = azurerm_route_table.private_route_table[0]
}

moved {
  from = azurerm_subnet_route_table_association.private_subnet_route_table_association_1
  to   = azurerm_subnet_route_table_association.private_subnet_route_table_association_1[0]
}

moved {
  from = azurerm_subnet_route_table_association.private_subnet_route_table_association_2
  to   = azurerm_subnet_route_table_association.private_subnet_route_table_association_2[0]
}

moved {
  from = azurerm_subnet_route_table_association.private_subnet_route_table_association_3
  to   = azurerm_subnet_route_table_association.private_subnet_route_table_association_3[0]
}
