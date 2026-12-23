# ──────────────────────────────────────────────────────────────────────────
# ecr_mirror -- keeps a copy of Ekai's public ECR registry in the ACR
# (root module's ecr_mirror). A CronJob runs mirror.sh with the managed
# identity modules/cluster created for it (workload identity). The first
# apply also runs it once and waits, so the chart and images are in the ACR
# before cicd's ArgoCD Application first syncs from it.
# ──────────────────────────────────────────────────────────────────────────

resource "kubernetes_namespace" "ecr_mirror" {
  metadata {
    name = var.job.namespace
  }
}

resource "kubernetes_service_account" "ecr_mirror" {
  metadata {
    name      = var.job.service_account
    namespace = kubernetes_namespace.ecr_mirror.metadata[0].name
    annotations = {
      "azure.workload.identity/client-id" = var.job.client_id
    }
  }
}

resource "kubernetes_config_map" "script" {
  metadata {
    name      = "ecr-mirror-script"
    namespace = kubernetes_namespace.ecr_mirror.metadata[0].name
  }

  data = {
    "mirror.sh" = file("${path.module}/mirror.sh")
  }
}

locals {
  env = {
    SUBSCRIPTION_ID    = var.subscription_id
    SOURCE_REGISTRY    = var.source_registry
    ACR_NAME           = var.job.acr_name
    PREFIX             = var.job.prefix
    IMAGE_REPOSITORIES = join(" ", var.job.image_repositories)
    IMAGE_TAGS         = join(" ", var.image_tags)
    CHART_REPOSITORIES = join(" ", var.job.chart_repositories)
  }
}

resource "kubernetes_cron_job_v1" "ecr_mirror" {
  # Created after the first copy finishes, so that its first run does not
  # import the same images at the same time and use up the public.ecr.aws
  # limit twice (concurrency_policy only stops runs of this CronJob from
  # overlapping).
  depends_on = [kubernetes_job_v1.first_copy]

  metadata {
    name      = "ecr-mirror"
    namespace = kubernetes_namespace.ecr_mirror.metadata[0].name
  }

  spec {
    schedule                      = var.schedule
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3

    job_template {
      metadata {}
      spec {
        backoff_limit = 1
        # Forbid skips every later run while one still runs, so a run that
        # hangs must end. 3 hours is less than the default 4-hour schedule and
        # leaves room for throttled imports.
        active_deadline_seconds = 10800

        template {
          metadata {
            labels = {
              "azure.workload.identity/use" = "true"
            }
          }

          spec {
            service_account_name = kubernetes_service_account.ecr_mirror.metadata[0].name
            restart_policy       = "Never"

            container {
              name    = "mirror"
              image   = var.azure_cli_image
              command = ["bash", "/scripts/mirror.sh"]

              dynamic "env" {
                for_each = local.env
                content {
                  name  = env.key
                  value = env.value
                }
              }

              resources {
                requests = { cpu = "50m", memory = "128Mi" }
                limits   = { memory = "512Mi" }
              }

              volume_mount {
                name       = "script"
                mount_path = "/scripts"
              }
            }

            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.script.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
}

# One run now, so the first apply leaves the chart and images in the ACR.
# Kept after it finishes (no TTL): a deleted Job would make every later plan
# recreate it.
resource "kubernetes_job_v1" "first_copy" {
  metadata {
    name      = "ecr-mirror-first-copy"
    namespace = kubernetes_namespace.ecr_mirror.metadata[0].name
  }

  spec {
    backoff_limit = 2

    template {
      metadata {
        labels = {
          "azure.workload.identity/use" = "true"
        }
      }

      spec {
        service_account_name = kubernetes_service_account.ecr_mirror.metadata[0].name
        restart_policy       = "Never"

        container {
          name    = "mirror"
          image   = var.azure_cli_image
          command = ["bash", "/scripts/mirror.sh"]

          dynamic "env" {
            for_each = local.env
            content {
              name  = env.key
              value = env.value
            }
          }

          resources {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { memory = "512Mi" }
          }

          volume_mount {
            name       = "script"
            mount_path = "/scripts"
          }
        }

        volume {
          name = "script"
          config_map {
            name = kubernetes_config_map.script.metadata[0].name
          }
        }
      }
    }
  }

  wait_for_completion = true

  # The first copy imports every image and chart version. public.ecr.aws
  # throttles the ACR's imports, and one image took 13 minutes on a real
  # ACR, so give it an hour.
  timeouts {
    create = "60m"
  }

  lifecycle {
    # The Job's pod spec is immutable, and a finished Job has nothing left
    # to update: later changes reach the CronJob only.
    ignore_changes = [spec]
  }
}
