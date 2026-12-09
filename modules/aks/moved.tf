# Installs from v0.1.x created cert-manager's identity, its federated
# credential and its DNS Zone Contributor assignment without count. Without
# these, adding count would make Terraform destroy and recreate all three.
# Safe to delete once every install has applied a version with them.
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
