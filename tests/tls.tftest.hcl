# The wildcard certificate's three sources (var.tls), against mocked
# providers. The apply runs share state, so switching an install between
# sources is exercised along the way.

mock_provider "azurerm" {}
mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

# tls stays real: it only parses and generates certificates locally.

# bootstrap and cluster are replaced by their outputs: the mocked azurerm
# provider validates resource IDs it generates at random, and Terraform before
# 1.11 can't override computed values at plan time.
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
    vnet_id                     = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.Network/virtualNetworks/vnet"
    aks_subnet_id               = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks"
    postgres_subnet_id          = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/ekai-saas-acme/providers/Microsoft.Network/virtualNetworks/vnet/subnets/postgres"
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

run "certificate" {
  module {
    source = "./tests/setup"
  }

  variables {
    dns_names = ["*.ekai.acme.com"]
  }
}

run "letsencrypt_is_the_default" {
  command = apply

  assert {
    condition     = output.tls_source == "letsencrypt" && output.tls_source_namespace == "cert-manager"
    error_message = "Without tls settings the certificate should come from Let's Encrypt, in cert-manager's namespace."
  }
}

run "acme_email_required_for_letsencrypt" {
  command = plan

  variables {
    acme_email = null
  }

  expect_failures = [var.acme_email]
}

run "acme_email_placeholder_rejected" {
  command = plan

  variables {
    acme_email = "REPLACE_ME"
  }

  expect_failures = [var.acme_email]
}

run "key_vault" {
  command = apply

  variables {
    acme_email = null
    tls = {
      source                     = "key_vault"
      key_vault_id               = "/subscriptions/99999999-8888-7777-6666-555555555555/resourceGroups/corp-certs/providers/Microsoft.KeyVault/vaults/corp-kv"
      key_vault_certificate_name = "ekai-wildcard"
    }
  }

  assert {
    condition     = output.tls_source == "key_vault" && output.tls_source_namespace == "ekai-tls-kv"
    error_message = "A Key Vault certificate should be synced into the ekai-tls-kv namespace."
  }
}

run "key_vault_needs_vault_and_certificate" {
  command = plan

  variables {
    tls = {
      source                     = "key_vault"
      key_vault_id               = "corp-kv"
      key_vault_certificate_name = "ekai-wildcard"
    }
  }

  expect_failures = [var.tls]
}

run "file" {
  command = apply

  variables {
    acme_email = null
    tls = {
      source = "file"
    }
    tls_certificate = {
      certificate_pem = run.certificate.certificate_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  assert {
    condition     = output.tls_source == "file" && output.tls_source_namespace == "ekai-tls-file"
    error_message = "A file certificate should be written into the ekai-tls-file namespace."
  }
}

run "file_needs_certificate" {
  command = plan

  variables {
    acme_email = null
    tls = {
      source = "file"
    }
  }

  expect_failures = [var.tls_certificate]
}

run "unknown_source_rejected" {
  command = plan

  variables {
    tls = {
      source = "acm"
    }
  }

  expect_failures = [var.tls]
}

run "placeholder_subscription_rejected" {
  command = plan

  variables {
    subscription_id = "00000000-0000-0000-0000-000000000000"
  }

  expect_failures = [var.subscription_id]
}

run "dns_zone_must_be_a_domain" {
  command = plan

  variables {
    dns_zone = "replace_me"
  }

  expect_failures = [var.dns_zone]
}

run "subscription_id_must_be_a_guid" {
  command = plan

  variables {
    subscription_id = "my-subscription"
  }

  expect_failures = [var.subscription_id]
}

run "chart_versions_must_be_complete" {
  command = plan

  variables {
    charts = {
      argo_cd = "10.20"
    }
  }

  expect_failures = [var.charts]
}
