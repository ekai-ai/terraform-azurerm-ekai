# The ECR mirror's copy job (modules/ecr_mirror), planned with a mocked
# Kubernetes provider. Run from the repo root:
#   terraform init -backend=false -test-directory=tests/ecr_mirror
#   terraform test -test-directory=tests/ecr_mirror

mock_provider "kubernetes" {}

variables {
  subscription_id = "11111111-2222-3333-4444-555555555555"
  source_registry = "public.ecr.aws/s7m9t1b0"
  schedule        = "0 */4 * * *"
  image_tags      = ["latest"]
  job = {
    acr_name           = "ekaiacme"
    prefix             = "ekai-acme-mirror"
    client_id          = "00000000-0000-0000-0000-00000000000f"
    namespace          = "ecr-mirror"
    service_account    = "ecr-mirror"
    image_repositories = ["ekai/ekai-backend", "ekai/ekai-frontend"]
    chart_repositories = ["ekai-helm/ekai-saas"]
  }
}

run "copy_job" {
  command = plan

  module {
    source = "./modules/ecr_mirror"
  }

  assert {
    condition     = kubernetes_cron_job_v1.ecr_mirror.spec[0].schedule == "0 */4 * * *" && kubernetes_cron_job_v1.ecr_mirror.spec[0].concurrency_policy == "Forbid"
    error_message = "The copy job must run on ecr_mirror.schedule, one run at a time."
  }

  assert {
    condition     = tonumber(kubernetes_cron_job_v1.ecr_mirror.spec[0].job_template[0].spec[0].active_deadline_seconds) < 4 * 3600
    error_message = "A copy that hangs must end before the next default run, or it blocks every later one."
  }

  assert {
    condition     = kubernetes_service_account.ecr_mirror.metadata[0].annotations["azure.workload.identity/client-id"] == "00000000-0000-0000-0000-00000000000f"
    error_message = "The ServiceAccount must carry the managed identity's client ID."
  }

  assert {
    condition     = kubernetes_cron_job_v1.ecr_mirror.spec[0].job_template[0].spec[0].template[0].metadata[0].labels["azure.workload.identity/use"] == "true"
    error_message = "The job's pods must use workload identity."
  }

  assert {
    condition = {
      for e in kubernetes_cron_job_v1.ecr_mirror.spec[0].job_template[0].spec[0].template[0].spec[0].container[0].env : e.name => e.value
      } == {
      SUBSCRIPTION_ID    = "11111111-2222-3333-4444-555555555555"
      SOURCE_REGISTRY    = "public.ecr.aws/s7m9t1b0"
      ACR_NAME           = "ekaiacme"
      PREFIX             = "ekai-acme-mirror"
      IMAGE_REPOSITORIES = "ekai/ekai-backend ekai/ekai-frontend"
      IMAGE_TAGS         = "latest"
      CHART_REPOSITORIES = "ekai-helm/ekai-saas"
    }
    error_message = "The copy job's environment must match mirror.sh's settings."
  }

  assert {
    condition     = kubernetes_job_v1.first_copy.wait_for_completion
    error_message = "The first apply must wait for the first copy."
  }
}
