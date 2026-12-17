# v0.1.x installs created these without count; keeps them from being recreated.
moved {
  from = azurerm_user_assigned_identity.cert_manager_uami
  to   = azurerm_user_assigned_identity.cert_manager_uami[0]
}

moved {
  from = azurerm_federated_identity_credential.cert_manager
  to   = azurerm_federated_identity_credential.cert_manager[0]
}

moved {
  from = azurerm_role_assignment.dns_contributor
  to   = azurerm_role_assignment.dns_contributor[0]
}
