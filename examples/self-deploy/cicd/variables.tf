# Values that come from the combined apply's state aren't declared here;
# cicd reads them via terraform_remote_state. Shared settings are declared
# again because this is a separate config fed by the same settings file.

variable "subscription_id" {
  description = "Azure subscription ID. Same subscription for every submodule."
  type        = string
}

variable "region" {
  description = "Azure region (e.g. northeurope). Must match the resource group's region."
  type        = string
}

variable "env_name" {
  description = "Environment slug (e.g. client1, qa, prod). Used in resource names and tags."
  type        = string
}

variable "resource_group_name" {
  description = "Pre-existing resource group (created out-of-band by scripts/init-state-backend.sh)."
  type        = string
}

variable "dns_zone" {
  description = "DNS zone for this env (e.g. client1.ekai.ai)."
  type        = string
}

variable "secrets_name" {
  description = "Master Key Vault secret name. Must match ../variables.tf's own derivation (coalesce(var.secrets_name, \"ekai-<env_name>\")) exactly -- the combined root already created this secret; this config only reads and extends it."
  type        = string
  default     = null
}

variable "namespace" {
  description = "K8s namespace where app workloads run."
  type        = string
  default     = "ekai-saas"
}

variable "tls_name" {
  description = "Must match ../variables.tf's own derivation (coalesce(var.tls_name, \"<env_name>-ekai-wildcard-tls\")) exactly."
  type        = string
  default     = null
}

variable "cicd_provider" {
  description = "CI/CD provider: \"none\" (self-service: Terraform generates the master secret and DB credentials) or \"github_actions\" (reads the client's pre-seeded master Key Vault secret)."
  type        = string
  default     = "none"
  validation {
    condition     = contains(["github_actions", "none"], var.cicd_provider)
    error_message = "cicd_provider must be 'github_actions' or 'none'."
  }
}

variable "tags" {
  description = "Common tags. Layer-specific tags are merged on top."
  type        = map(string)
  default     = {}
}

# --- cicd_provider = "github_actions" only ---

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

# --- cicd_provider = "none" (self-service) only ---

variable "existing_image_registry_base_url" {
  description = "cicd_provider = \"none\" only: registry the app images are pulled from, as host/path (no https:// or oci:// prefix). Null (or \"\", as older settings files have it) uses Ekai's public registry, public.ecr.aws/s7m9t1b0 -- set it only if you mirror the images."
  type        = string
  default     = null

  validation {
    condition     = var.existing_image_registry_base_url == null || var.existing_image_registry_base_url == "" || can(regex("^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)*$", var.existing_image_registry_base_url))
    error_message = "existing_image_registry_base_url must be a registry host and path, like \"public.ecr.aws/s7m9t1b0\" -- no https:// or oci:// prefix, no trailing slash."
  }

  validation {
    condition     = var.existing_image_registry_base_url == null || var.existing_image_registry_base_url == "" || var.cicd_provider == "none"
    error_message = "existing_image_registry_base_url only applies when cicd_provider = \"none\"; with github_actions the pipeline decides where images come from. Remove it."
  }
}

variable "helm_chart_repo_url" {
  description = "cicd_provider = \"none\" only: OCI registry the ekai-saas chart is pulled from, as host/path (no oci:// prefix, no chart name). Null (or \"\", as older settings files have it) uses Ekai's public one, public.ecr.aws/s7m9t1b0/ekai-helm -- set it only if you mirror the chart."
  type        = string
  default     = null

  validation {
    condition     = var.helm_chart_repo_url == null || var.helm_chart_repo_url == "" || can(regex("^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)*$", var.helm_chart_repo_url))
    error_message = "helm_chart_repo_url must be a registry host and path, like \"public.ecr.aws/s7m9t1b0/ekai-helm\" -- no oci:// prefix, no trailing slash, no chart name."
  }

  validation {
    condition     = var.helm_chart_repo_url == null || var.helm_chart_repo_url == "" || var.cicd_provider == "none"
    error_message = "helm_chart_repo_url only applies when cicd_provider = \"none\"; with github_actions ArgoCD deploys from the manifests repo instead. Remove it."
  }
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

variable "shared_service_account_name" {
  description = "ServiceAccount every service runs as (cicd_provider = \"none\" only). Must match the ekai-saas Helm chart's serviceAccountName value."
  type        = string
  default     = "ekai-app-sa"
}
