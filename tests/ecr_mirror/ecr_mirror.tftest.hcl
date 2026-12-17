# ArgoCD Image Updater with and without the ECR mirror (var.ecr_mirror),
# run against modules/microservices_CD with mocked providers -- no Azure
# account or cluster needed, nothing is created. Run from the repo root:
#   terraform init -backend=false -test-directory=tests/ecr_mirror
#   terraform test -test-directory=tests/ecr_mirror

mock_provider "azurerm" {}
mock_provider "kubernetes" {}
mock_provider "time" {}

# No mock_provider "kubectl" or "argocd": a test file takes them as
# hashicorp/kubectl and hashicorp/argocd, not the alekc and argoproj-labs
# providers the module uses, and Terraform rejects the mismatch. The real
# providers run instead, and these overrides keep them from being called.
override_resource {
  target = kubectl_manifest.image_updater
}

# The overrides keep kubectl from being called, but Terraform still
# configures it, and it fails without a kubeconfig (as in CI). Point it at a
# host that is never contacted.
provider "kubectl" {
  load_config_file = false
  host             = "https://127.0.0.1"
}

override_resource {
  target = argocd_repository.helm_chart_repo
}

override_resource {
  target = argocd_application.ekai_frontend
}

variables {
  env                 = "acme"
  source_type         = "helm"
  dns_zone            = "ekai.acme.com"
  resource_group_name = "ekai-saas-acme"
  namespace           = "ekai-saas"
  helm_repo_url       = "public.ecr.aws/s7m9t1b0/ekai-helm"
}

run "mirror_off_watches_public_ecr" {
  command = plan

  module {
    source = "./modules/microservices_CD"
  }

  assert {
    condition     = local.image_updater_annotations["argocd-image-updater.argoproj.io/image-list"] == "backend=public.ecr.aws/s7m9t1b0/ekai/ekai-backend:latest,document-worker=public.ecr.aws/s7m9t1b0/ekai/ekai-document-worker:latest,erd=public.ecr.aws/s7m9t1b0/ekai/ekai-erd:latest,frontend=public.ecr.aws/s7m9t1b0/ekai/ekai-frontend:latest,profile-worker=public.ecr.aws/s7m9t1b0/ekai/ekai-profile-worker:latest"
    error_message = "With the mirror off, Image Updater must keep watching Ekai's public registry."
  }

  assert {
    condition     = argocd_repository.helm_chart_repo[0].username == null
    error_message = "With the mirror off, ArgoCD reads the public chart repository without credentials."
  }

  assert {
    condition     = length(kubernetes_secret.image_updater_pull) == 0
    error_message = "With the mirror off, no pull secret is needed."
  }

  assert {
    condition     = length([for k, v in local.image_updater_annotations : k if endswith(k, ".pull-secret")]) == 0
    error_message = "With the mirror off, no image may reference a pull secret."
  }
}

run "mirror_on_watches_the_acr" {
  command = plan

  module {
    source = "./modules/microservices_CD"
  }

  variables {
    image_updater_registry      = "ekaiacme.azurecr.io/ekai-acme-mirror"
    image_updater_pull_username = "ekai-acme-mirror-pull"
    image_updater_pull_password = "test-password"
    helm_repo_url               = "ekaiacme.azurecr.io/ekai-acme-mirror/ekai-helm"
    helm_repo_username          = "ekai-acme-mirror-pull"
    helm_repo_password          = "test-password"
  }

  assert {
    condition     = argocd_repository.helm_chart_repo[0].repo == "ekaiacme.azurecr.io/ekai-acme-mirror/ekai-helm" && argocd_repository.helm_chart_repo[0].username == "ekai-acme-mirror-pull"
    error_message = "With the mirror on, ArgoCD must read the chart from the ACR with the mirror's token."
  }

  assert {
    condition     = alltrue([for img in split(",", local.image_updater_annotations["argocd-image-updater.argoproj.io/image-list"]) : startswith(split("=", img)[1], "ekaiacme.azurecr.io/ekai-acme-mirror/ekai/ekai-")])
    error_message = "With the mirror on, Image Updater must watch the ACR, or it writes public.ecr.aws back into each image.repository."
  }

  assert {
    condition     = alltrue([for alias in ["backend", "frontend", "erd", "document-worker", "profile-worker"] : local.image_updater_annotations["argocd-image-updater.argoproj.io/${alias}.pull-secret"] == "pullsecret:argocd/ekai-image-updater-pull"])
    error_message = "Every watched image must use the ACR pull secret."
  }

  assert {
    condition     = jsondecode(kubernetes_secret.image_updater_pull[0].data[".dockerconfigjson"]).auths["ekaiacme.azurecr.io"].auth == base64encode("ekai-acme-mirror-pull:test-password")
    error_message = "The pull secret must hold the token for the ACR's login server, without the repository path."
  }
}
