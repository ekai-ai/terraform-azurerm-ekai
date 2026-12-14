# modules/tls_secret on its own: what the client's certificate turns into
# in the cluster, for each source. Run from the repo root: terraform test

mock_provider "azurerm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}

variables {
  tls_name          = "acme-ekai-wildcard-tls"
  target_namespaces = ["ekai-saas", "argocd"]
}

run "certificate" {
  module {
    source = "./tests/setup"
  }

  variables {
    dns_names = ["*.ekai.acme.com"]
  }
}

run "expiring_certificate" {
  module {
    source = "./tests/setup"
  }

  variables {
    dns_names             = ["*.ekai.acme.com"]
    validity_period_hours = 240
  }
}

run "file_writes_a_reflected_tls_secret" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "file"
    certificate_pem    = run.certificate.certificate_pem
    private_key_pem    = run.certificate.private_key_pem
  }

  assert {
    condition     = kubernetes_secret.file[0].type == "kubernetes.io/tls" && kubernetes_secret.file[0].metadata[0].namespace == "ekai-tls-file"
    error_message = "The certificate should be a kubernetes.io/tls secret in ekai-tls-file."
  }

  assert {
    condition     = kubernetes_secret.file[0].metadata[0].annotations["reflector.v1.k8s.emberstack.com/reflection-auto-namespaces"] == "ekai-saas,argocd"
    error_message = "Reflector should copy the secret into the app and ArgoCD namespaces."
  }

  assert {
    condition     = length(azurerm_role_assignment.eso_client_certificate) == 0 && length(kubectl_manifest.client_certificate) == 0
    error_message = "A file certificate needs nothing from Key Vault."
  }
}

run "file_missing_content_fails_the_plan" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "file"
  }

  expect_failures = [kubernetes_secret.file]
}

run "file_expiring_soon_warns" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "file"
    certificate_pem    = run.expiring_certificate.certificate_pem
    private_key_pem    = run.expiring_certificate.private_key_pem
  }

  expect_failures = [check.tls_certificate_expiry]
}

run "key_vault_grants_eso_one_certificate" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source         = "key_vault"
    key_vault_id               = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/corp-certs/providers/Microsoft.KeyVault/vaults/corp-kv"
    key_vault_certificate_name = "ekai-wildcard"
    eso_principal_id           = "00000000-1111-2222-3333-444444444444"
    tenant_id                  = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  }

  assert {
    condition     = azurerm_role_assignment.eso_client_certificate[0].scope == "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/corp-certs/providers/Microsoft.KeyVault/vaults/corp-kv/secrets/ekai-wildcard"
    error_message = "ESO should get read access to the one certificate's secret, not the whole vault."
  }

  assert {
    condition     = azurerm_role_assignment.eso_client_certificate[0].role_definition_name == "Key Vault Secrets User"
    error_message = "ESO only needs to read the certificate."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.client_secret_store[0].yaml_body).spec.provider.azurekv.vaultUrl == "https://corp-kv.vault.azure.net"
    error_message = "The ClusterSecretStore should point at the client's vault."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.client_secret_store[0].yaml_body).spec.conditions[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "ekai-tls-kv"
    error_message = "Only ekai-tls-kv should be able to use the store holding the client's certificate."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.client_certificate[0].yaml_body).spec.data[0].remoteRef.key == "secret/ekai-wildcard"
    error_message = "ESO should read the certificate's secret, which holds the private key."
  }

  assert {
    condition     = yamldecode(kubectl_manifest.client_certificate[0].yaml_body).spec.target.template.type == "kubernetes.io/tls"
    error_message = "The synced secret should be a kubernetes.io/tls secret."
  }

  assert {
    condition     = length(kubernetes_secret.file) == 0
    error_message = "Key Vault mode shouldn't write the secret itself."
  }
}

run "unknown_source_rejected" {
  command = plan

  module {
    source = "./modules/tls_secret"
  }

  variables {
    certificate_source = "letsencrypt"
  }

  expect_failures = [var.certificate_source]
}
