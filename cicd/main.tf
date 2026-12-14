# Separate apply from ../ because the argocd provider's password must be known
# before apply (see ../main.tf).

module "cicd" {
  source = "../modules/cicd"

  env_name            = var.env_name
  region              = var.region
  resource_group_name = var.resource_group_name
  secrets_name        = local.secrets_name
  namespace           = var.namespace
  dns_zone            = var.dns_zone
  tls_name            = coalesce(var.tls_name, "${var.env_name}-ekai-wildcard-tls")
  cicd_provider       = var.cicd_provider
  tags                = var.tags

  github_owner              = var.github_owner
  manifests_reponame        = var.manifests_reponame
  manifests_branch          = var.manifests_branch
  manifests_path            = var.manifests_path
  cd_repos                  = var.cd_repos
  registries                = var.registries
  dockerhub_username        = var.dockerhub_username
  dockerhub_token           = var.dockerhub_token
  aws_ecr_access_key_id     = var.aws_ecr_access_key_id
  aws_ecr_secret_access_key = var.aws_ecr_secret_access_key

  # With the ECR mirror on, the images, Image Updater and the chart all come
  # from the ACR. existing_image_registry_base_url and helm_chart_repo_url
  # must then be unset or name the mirror's source (a postcondition in
  # providers.tf refuses anything else). Image Updater and ArgoCD sign in
  # with the mirror's read-only ACR token.
  existing_image_registry_base_url = local.ecr_mirror_base_url != null ? local.ecr_mirror_base_url : coalesce(var.existing_image_registry_base_url, "public.ecr.aws/s7m9t1b0")
  image_updater_registry           = local.ecr_mirror_base_url
  image_updater_pull_username      = local.ecr_mirror_pull_username
  image_updater_pull_password      = local.ecr_mirror_pull_password
  helm_chart_repo_url              = local.ecr_mirror_base_url != null ? "${local.ecr_mirror_base_url}/ekai-helm" : coalesce(var.helm_chart_repo_url, "public.ecr.aws/s7m9t1b0/ekai-helm")
  helm_chart_repo_username         = local.ecr_mirror_pull_username
  helm_chart_repo_password         = local.ecr_mirror_pull_password
  helm_chart_version               = var.helm_chart_version
  image_tag                        = var.image_tag
  ingress_class_name               = var.ingress_class_name
  shared_service_account_name      = var.shared_service_account_name

  aks_cluster_name          = data.terraform_remote_state.combined.outputs.aks_cluster_name
  acr_id                    = data.terraform_remote_state.combined.outputs.acr_id
  acr_login_server          = data.terraform_remote_state.combined.outputs.acr_login_server
  key_vault_id              = local.key_vault_id
  oidc_issuer_url           = data.terraform_remote_state.combined.outputs.oidc_issuer_url
  cluster_secret_store_name = data.terraform_remote_state.combined.outputs.cluster_secret_store_name
}
