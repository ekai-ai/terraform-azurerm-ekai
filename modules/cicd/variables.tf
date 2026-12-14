# ────────────────────────────────────────────────────────────────────────────
# cicd submodule variables. AKS connection details are NOT declared here --
# the root module's kubernetes/kubectl/argocd provider blocks are fed
# directly from module.cluster's / module.platform's outputs (see
# ../../providers.tf).
# ────────────────────────────────────────────────────────────────────────────

variable "env_name" {
  description = "Environment slug (e.g. client1, qa, prod). Used in resource names and tags."
  type        = string
}

variable "region" {
  description = "Azure region (e.g. northeurope). Must match the resource group's region."
  type        = string
}

variable "resource_group_name" {
  description = "Pre-existing resource group (created out-of-band by scripts/init-state-backend.sh)."
  type        = string
}

variable "secrets_name" {
  description = "Master Key Vault secret name holding DB credentials + (non-self-service only) github_token/username/email. Also the self-service customer secret Terraform generates directly when cicd_provider = \"none\"."
  type        = string
}

variable "namespace" {
  type        = string
  description = "K8s namespace where app workloads run (e.g. ekai-saas)."
}

variable "dns_zone" {
  description = "DNS zone for this env (e.g. client1.ekai.ai)."
  type        = string
}

variable "tls_name" {
  description = "Name of the Kubernetes Secret holding the wildcard TLS certificate, which reflector copies into the app and ArgoCD namespaces."
  type        = string
}

variable "cicd_provider" {
  description = <<-EOT
    CI/CD provider for building and pushing Docker images.
      github_actions — GitHub Actions workflows with OIDC → Entra app. Client
                       must pre-seed the master Key Vault secret with
                       github_token/github_username/github_email (see
                       modules/cluster's file header for the two-step apply
                       this requires now that Key Vault is Terraform-managed).
      none           — self-service client mode: no CI at all. Images come
                       from existing_image_registry_base_url (Ekai-published,
                       cross-cloud public registry); ArgoCD deploys the
                       ekai-saas Helm chart Ekai maintains instead of a
                       git-based manifest sync.
  EOT
  type        = string
  default     = "none"
  validation {
    condition     = contains(["github_actions", "none"], var.cicd_provider)
    error_message = "cicd_provider must be 'github_actions' or 'none'."
  }
}

# ── Formerly read via `data "terraform_remote_state" "cluster"` / "platform" ──
# Wired automatically from the cluster/platform submodules' outputs by the
# root module — nothing to set in tfvars for these.

variable "aks_cluster_name" {
  description = "AKS cluster name (github_actions only: the CI module looks the cluster up by it)."
  type        = string
}

variable "acr_id" {
  description = "ID of the ACR the CD workflows push to (github_actions only)."
  type        = string
}

variable "acr_login_server" {
  description = "Login server of that ACR (e.g. <name>.azurecr.io)."
  type        = string
}

variable "key_vault_id" {
  description = "ID of the Key Vault holding the master secret."
  type        = string
}

variable "oidc_issuer_url" {
  description = "AKS OIDC issuer URL (sourced from the cluster submodule's output) -- used for the self-service shared app identity's federated credential."
  type        = string
}

variable "cluster_secret_store_name" {
  description = "ESO ClusterSecretStore the app's ExternalSecret reads from."
  type        = string
}

# ═══════════════════════════════════════════════════════════════════════════
# github_actions path only (cicd_provider = "github_actions")
# ═══════════════════════════════════════════════════════════════════════════

variable "github_owner" {
  description = "GitHub org/user that owns the application and manifests repositories (github_actions only)."
  type        = string
  default     = ""
}

variable "manifests_reponame" {
  description = "Name of the Kubernetes manifests repository (github_actions only)."
  type        = string
  default     = "deployment-files"
}

variable "manifests_branch" {
  description = "Branch of the manifests repository that ArgoCD syncs from and workflows commit image updates to (github_actions only)."
  type        = string
  default     = ""
}

variable "manifests_path" {
  description = "Path inside the manifests repo where service YAMLs live (github_actions only)."
  type        = string
  default     = "manifest-files"
}

variable "cd_repos" {
  description = "Application repos to generate GitHub Actions CD workflows, ACR auth secrets and federated Entra credentials for (github_actions only)."
  type = list(object({
    name            = string
    reponame        = string
    repo_env        = string
    image_path      = optional(string, ".")
    dockerfile      = optional(string, "Dockerfile")
    deployment_yaml = string
  }))
  default = []
}

variable "registries" {
  description = "Container registries the CD workflows push images to (github_actions only). DockerHub and AWS ECR only get GitHub secrets."
  type = object({
    azure = object({ enabled = bool })
    dockerhub = object({
      enabled   = bool
      namespace = string
    })
    aws_ecr = object({
      enabled      = bool
      registry_url = string
      region       = string
    })
  })
  default = {
    azure     = { enabled = true }
    dockerhub = { enabled = false, namespace = "" }
    aws_ecr   = { enabled = false, registry_url = "", region = "" }
  }
}

variable "dockerhub_username" {
  description = "DockerHub username for `docker login` (only used when registries.dockerhub.enabled)."
  type        = string
  default     = ""
  sensitive   = true
}

variable "dockerhub_token" {
  description = "DockerHub access token (only used when registries.dockerhub.enabled)."
  type        = string
  default     = ""
  sensitive   = true
}

variable "aws_ecr_access_key_id" {
  description = "AWS access key ID used by the workflow to authenticate to ECR (only used when registries.aws_ecr.enabled)."
  type        = string
  default     = ""
  sensitive   = true
}

variable "aws_ecr_secret_access_key" {
  description = "AWS secret access key used by the workflow to authenticate to ECR (only used when registries.aws_ecr.enabled)."
  type        = string
  default     = ""
  sensitive   = true
}

# ═══════════════════════════════════════════════════════════════════════════
# cicd_provider = "none" (self-service) only
# ═══════════════════════════════════════════════════════════════════════════

variable "existing_image_registry_base_url" {
  description = "Container registry base URL the ekai-saas chart pulls app images from (cicd_provider = \"none\" only), e.g. \"public.ecr.aws/s7m9t1b0\"."
  type        = string
  default     = ""
}

variable "helm_chart_repo_url" {
  description = "OCI registry Ekai publishes the ekai-saas chart to (cicd_provider = \"none\" only), e.g. \"public.ecr.aws/s7m9t1b0/ekai-helm\" — bare host+path, no \"oci://\" prefix and no chart name suffix. Public unless helm_chart_repo_username is set."
  type        = string
  default     = ""
}

variable "helm_chart_version" {
  description = "Chart version to deploy (cicd_provider = \"none\" only). Defaults to \"*\" — ArgoCD always tracks and auto-syncs whatever version is latest in the Helm repo. Set an exact version to pin instead."
  type        = string
  default     = "*"
}

variable "image_tag" {
  description = "Application image tag to deploy (cicd_provider = \"none\" only) — passed through as the ekai-saas chart's imageTag."
  type        = string
  default     = "latest"
}

variable "ingress_class_name" {
  description = "IngressClass of the app's ingress."
  type        = string
  default     = "nginx"
}

variable "helm_chart_repo_username" {
  description = "Username ArgoCD signs in to helm_chart_repo_url with (cicd_provider = \"none\" only). null when that registry is public. Set from the combined apply's ECR mirror."
  type        = string
  default     = null
}

variable "helm_chart_repo_password" {
  description = "Password for helm_chart_repo_username."
  type        = string
  default     = null
  sensitive   = true
}

variable "image_updater_registry" {
  description = "Registry base URL ArgoCD Image Updater watches for new app image digests (cicd_provider = \"none\" only). null keeps Ekai's public registry. Set from the combined apply's ECR mirror."
  type        = string
  default     = null
}

variable "image_updater_pull_username" {
  description = "Username Image Updater signs in to image_updater_registry with. null when that registry is public."
  type        = string
  default     = null
}

variable "image_updater_pull_password" {
  description = "Password for image_updater_pull_username."
  type        = string
  default     = null
  sensitive   = true
}

variable "shared_service_account_name" {
  description = "ServiceAccount every service runs as (cicd_provider = \"none\" only). Must match the ekai-saas Helm chart's serviceAccountName value."
  type        = string
  default     = "ekai-app-sa"
}

variable "tags" {
  description = "Common tags. Layer-specific tags are merged on top."
  type        = map(string)
  default     = {}
}
