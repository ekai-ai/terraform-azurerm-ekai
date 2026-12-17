# Provider configuration for bootstrap + cluster + platform. argocd, github and
# azuread are configured in ./cicd/providers.tf: only modules/cicd uses them,
# and cicd is a separate apply (see main.tf).
#
# ~> 1.9: variable validations that reference other variables need 1.9+.

terraform {
  required_version = "~> 1.9"

  # No backend: this is a reusable module. examples/self-deploy/root/ is the
  # applied root config.
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.9.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.1.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.0"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "~> 3.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "azurerm" {
  features {
    key_vault {
      # Without this, re-applying after a destroy fails with "Vault name
      # already in use" until the 7-day soft-delete retention expires.
      recover_soft_deleted_key_vaults = true
      # Off by default: purge can only be granted at subscription scope (see
      # var.purge_vault_on_destroy).
      purge_soft_delete_on_destroy = var.purge_vault_on_destroy
    }
  }
  subscription_id = var.subscription_id

  # self-deploy.sh registers the resource providers as the admin. The deployer
  # SP can't, so azurerm's auto-registration would 403 on a new subscription.
  resource_provider_registrations = "none"
}

# Configured from the AKS cluster this same apply creates. Terraform doesn't
# connect until the first kubernetes/helm/kubectl resource, by which time AKS
# exists.
provider "kubernetes" {
  host                   = module.cluster.aks_host
  client_certificate     = base64decode(module.cluster.aks_client_certificate)
  client_key             = base64decode(module.cluster.aks_client_key)
  cluster_ca_certificate = base64decode(module.cluster.aks_cluster_ca_certificate)
}

provider "helm" {
  kubernetes = {
    host                   = module.cluster.aks_host
    client_certificate     = base64decode(module.cluster.aks_client_certificate)
    client_key             = base64decode(module.cluster.aks_client_key)
    cluster_ca_certificate = base64decode(module.cluster.aks_cluster_ca_certificate)
  }
}

provider "kubectl" {
  host                   = module.cluster.aks_host
  client_certificate     = base64decode(module.cluster.aks_client_certificate)
  client_key             = base64decode(module.cluster.aks_client_key)
  cluster_ca_certificate = base64decode(module.cluster.aks_cluster_ca_certificate)
  load_config_file       = false
  # These come from the cluster this same apply creates, so they're unknown on
  # a new env's first plan. alekc/kubectl v3 fails provider configure on that
  # unless the client is built lazily (gavinbunney only logged a warning).
  lazy_load = true
}
