# ──────────────────────────────────────────────────────────────────────────────
# Root providers (bootstrap + cluster + platform) — required_providers is the
# union of what THESE 3 submodules' trees actually use. Provider
# *configuration* blocks (provider "azurerm" {}, "kubernetes" {}, "helm" {},
# "kubectl" {}) live here — the bootstrap/cluster/platform submodules cannot
# declare their own provider config, only require providers via their own
# required_providers block (kept in each modules/<name>/providers.tf for
# documentation).
#
# provider "argocd" / "github" / "azuread" are intentionally NOT declared
# here (moved to ./cicd/providers.tf instead): nothing under
# bootstrap/cluster/platform's module tree creates an
# argocd_*/github_*/azuread_* resource — only modules/cicd does (via
# modules/microservices_CD and modules/github_action), and that module is not
# part of this root anymore. See main.tf's file header for the full reasoning
# on why cicd stays a separate apply.
#
# required_version — ~> 1.9 (1.9 or any later 1.x), the minimum README.md
# lists: variable validations here check one variable against another
# (acme_email is only required when tls.source = "letsencrypt"), which
# Terraform 1.9 added. Every module in the repo carries the same constraint,
# so a Terraform 2.x can't be picked up unnoticed. CI validates and tests with
# 1.9.8 and the current 1.x.
# ──────────────────────────────────────────────────────────────────────────────

terraform {
  required_version = "~> 1.9"

  # No backend block here — this directory is a reusable Terraform module
  # (a plain relative `source` for anyone using this repo directly), not a
  # state-holding root config. The actual root config that DOES declare a
  # backend and gets applied is examples/self-deploy/root/ — see that
  # directory's main.tf, and scripts/init-state-backend.sh for how its
  # backend config is generated.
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
      # Auto-recover any soft-deleted KV with the same name in the same
      # subscription/region. Without this, re-applying after a destroy fails
      # with "Vault name already in use" until the 7-day retention expires.
      recover_soft_deleted_key_vaults = true
      # If a previous destroy soft-deleted the KV, purge it immediately
      # instead of leaving it in the 7-day retention window — needed for
      # self-deploy.sh/self-deploy-destroy.sh's destroy-then-reapply-same-name
      # loop used in internal testing. Defaults to false: a real customer's
      # destroy should just leave the vault soft-deleted for Azure's normal
      # 7-day window, since the purge action can only ever be granted at
      # subscription scope (see var.purge_vault_on_destroy's description).
      purge_soft_delete_on_destroy = var.purge_vault_on_destroy
    }
  }
  subscription_id = var.subscription_id

  # scripts/self-deploy.sh registers every provider this config needs (Step 1)
  # as the admin running it. Terraform runs as the deployer SP, which only has
  # Owner on one resource group and can't register providers, so azurerm's own
  # "core" auto-registration fails with 403 on a brand-new subscription.
  resource_provider_registrations = "none"
}

# No provider "azuread" {} here — nothing under bootstrap/cluster/platform's
# module tree creates an azuread_* resource anymore (modules/key_vault's ESO
# identity moved to a plain azurerm_user_assigned_identity). Only
# modules/github_action still does, and that's part of ./cicd/'s separate
# apply (see ./cicd/providers.tf), not this root.

# Kubernetes/Helm/kubectl providers — configured from the cluster submodule's
# own outputs. This is a same-apply "provider configured from a resource this
# apply also creates" pattern, using AKS's STATIC kube_config cert fields
# (client_certificate/client_key/cluster_ca_certificate), not a deferred-auth
# escape hatch like AWS's `exec` block. This is the standard, documented
# pattern for a single-apply AKS + in-cluster-workloads Terraform config
# (Microsoft's own AKS + Terraform tutorials configure the kubernetes/helm
# providers this exact way) — Terraform defers actually connecting until the
# first kubernetes/helm/kubectl resource is planned/applied (all of which
# live inside the cluster/platform submodules), by which time AKS already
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
