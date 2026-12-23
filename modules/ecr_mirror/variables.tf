variable "subscription_id" {
  description = "Subscription that holds the ACR."
  type        = string
}

variable "source_registry" {
  description = "Public ECR registry alias to copy from, e.g. \"public.ecr.aws/s7m9t1b0\"."
  type        = string
}

variable "schedule" {
  description = "Cron expression (UTC) for the copy job."
  type        = string
}

variable "image_tags" {
  description = "Image tags to check on every run, for every image repository. A tag is copied again when its digest changed upstream."
  type        = list(string)
}

variable "job" {
  description = "modules/cluster's ecr_mirror_job output: the ACR, the target prefix, the managed identity, and the repositories to copy."
  type = object({
    acr_name           = string
    prefix             = string
    client_id          = string
    namespace          = string
    service_account    = string
    image_repositories = list(string)
    chart_repositories = list(string)
  })
}

variable "azure_cli_image" {
  description = "Container image that runs the copy script."
  type        = string
  default     = "mcr.microsoft.com/azure-cli:2.94.1"
}
