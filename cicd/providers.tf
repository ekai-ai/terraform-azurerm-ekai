# argocd's password comes from the combined apply's remote state, which is
# known before this apply starts; that's why cicd is a separate apply.

terraform {
  required_version = "~> 1.9"

  # No backend: this is a reusable module. examples/self-deploy/cicd/ is the
  # applied root config.
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.9.0"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.0"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "~> 3.0"
    }
    argocd = {
      source  = "argoproj-labs/argocd"
      version = "~> 7.11.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
    github = {
      source  = "integrations/github"
      version = "~> 6.6.0"
    }
  }
}

data "terraform_remote_state" "combined" {
  backend = "azurerm"
  config = {
    resource_group_name  = var.resource_group_name
    storage_account_name = "ekaiterraform${var.env_name}"
    container_name       = "ekaitfstate"
    key                  = "${var.env_name}/combined.tfstate"
    # The state account has key access off.
    use_azuread_auth = true
  }

  # With the ECR mirror on (ecr_mirror.enabled in the combined apply), the
  # chart and the images come from the mirror in the ACR, which copies only
  # ecr_mirror.source and ecr_mirror.image_tags. Refuse settings here that
  # the mirror would silently override or cannot serve.
  lifecycle {
    postcondition {
      condition = try(self.outputs.ecr_mirror_settings, null) == null || (
        contains(["", try(self.outputs.ecr_mirror_settings.source, "")], var.existing_image_registry_base_url == null ? "" : var.existing_image_registry_base_url) &&
        contains(["", "${try(self.outputs.ecr_mirror_settings.source, "")}/ekai-helm"], var.helm_chart_repo_url == null ? "" : var.helm_chart_repo_url)
      )
      error_message = "The combined apply mirrors Ekai's registry into the ACR (ecr_mirror), and the cluster pulls the chart and images from that mirror. Remove existing_image_registry_base_url and helm_chart_repo_url, or set ecr_mirror = { enabled = false } in the combined apply to use your own registry."
    }

    postcondition {
      condition     = try(self.outputs.ecr_mirror_settings, null) == null || contains(try(self.outputs.ecr_mirror_settings.image_tags, []), var.image_tag)
      error_message = "image_tag must be one of the combined apply's ecr_mirror.image_tags: the mirror in the ACR copies only those tags."
    }
  }
}

locals {
  secrets_name = coalesce(var.secrets_name, "ekai-${var.env_name}")

  aks_host                   = data.terraform_remote_state.combined.outputs.aks_host
  aks_client_certificate     = data.terraform_remote_state.combined.outputs.aks_client_certificate
  aks_client_key             = data.terraform_remote_state.combined.outputs.aks_client_key
  aks_cluster_ca_certificate = data.terraform_remote_state.combined.outputs.aks_cluster_ca_certificate
  key_vault_id               = data.terraform_remote_state.combined.outputs.key_vault_id
  argocd_admin_password      = data.terraform_remote_state.combined.outputs.argocd_admin_password_plaintext

  # ECR mirror in the ACR (ecr_mirror.enabled in the combined apply). try():
  # a combined state written before this feature has none of these outputs.
  ecr_mirror_base_url      = try(data.terraform_remote_state.combined.outputs.ecr_mirror_base_url, null)
  ecr_mirror_pull_username = try(data.terraform_remote_state.combined.outputs.ecr_mirror_pull_username, null)
  ecr_mirror_pull_password = try(data.terraform_remote_state.combined.outputs.ecr_mirror_pull_password, null)

  self_service = var.cicd_provider == "none"
}

provider "azurerm" {
  features {
    key_vault {
      recover_soft_deleted_key_vaults = true
      purge_soft_delete_on_destroy    = true
    }
  }
  subscription_id = var.subscription_id

  # Same as ../providers.tf: self-deploy.sh registers the providers, and the
  # resource-group-scoped deployer SP can't.
  resource_provider_registrations = "none"
}

provider "azuread" {}

provider "kubernetes" {
  host                   = local.aks_host
  client_certificate     = base64decode(local.aks_client_certificate)
  client_key             = base64decode(local.aks_client_key)
  cluster_ca_certificate = base64decode(local.aks_cluster_ca_certificate)
}

provider "kubectl" {
  host                   = local.aks_host
  client_certificate     = base64decode(local.aks_client_certificate)
  client_key             = base64decode(local.aks_client_key)
  cluster_ca_certificate = base64decode(local.aks_cluster_ca_certificate)
  load_config_file       = false
}

# Port-forward instead of server_addr: the public ArgoCD hostname may not
# resolve yet right after DNS changes, failing with `no such host`.
provider "argocd" {
  port_forward_with_namespace = "argocd"
  username                    = "admin"
  password                    = local.argocd_admin_password
  insecure                    = true

  # argocd-server runs with server.insecure=true (HTTP only); without this the
  # provider tries TLS and fails with `EOF`.
  plain_text = true

  kubernetes {
    host                   = local.aks_host
    client_certificate     = base64decode(local.aks_client_certificate)
    client_key             = base64decode(local.aks_client_key)
    cluster_ca_certificate = base64decode(local.aks_cluster_ca_certificate)
  }
}

# For cicd_provider = "github_actions". Reads the master secret here because a
# provider block can't be fed from a value computed inside a child module.
data "azurerm_key_vault_secret" "master_for_github_provider" {
  count        = local.self_service ? 0 : 1
  name         = local.secrets_name
  key_vault_id = local.key_vault_id
}

locals {
  _github_secret   = local.self_service ? {} : jsondecode(data.azurerm_key_vault_secret.master_for_github_provider[0].value)
  _github_token    = local.self_service ? "" : local._github_secret["github_token"]
  _github_username = local.self_service ? "" : local._github_secret["github_username"]
}

provider "github" {
  token = local._github_token
  # coalesce() skips null but not "", which is github_owner's default.
  owner = var.github_owner != "" ? var.github_owner : local._github_username
}
