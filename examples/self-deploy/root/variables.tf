# Variables cicd also needs are declared again in cicd/variables.tf.

# --- Shared ---

variable "subscription_id" {
  description = "Azure subscription ID. Same subscription for every submodule."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$", var.subscription_id))
    error_message = "subscription_id isn't a subscription ID: it must be a GUID, 8-4-4-4-12 hex digits (e.g. 1b2c3d4e-0000-4a5b-8c9d-0123456789ab). Copy it from the Azure Portal (Subscriptions) or `az account show --query id -o tsv`."
  }

  validation {
    condition     = var.subscription_id != "00000000-0000-0000-0000-000000000000"
    error_message = "subscription_id is still the template's 00000000-0000-0000-0000-000000000000 placeholder. Set it to the ID of the subscription to deploy into."
  }
}

variable "purge_vault_on_destroy" {
  description = <<-EOT
    Purge a soft-deleted Key Vault immediately on destroy instead of leaving
    it in Azure's normal 7-day soft-delete retention window.
      false (default) — self-service/customer deployments. Destroy leaves the
                         vault soft-deleted for 7 days, Azure's own safe
                         default. Needs no extra Azure permission from the
                         customer.
      true             — internal fast destroy/reapply test loops only. Also
                         requires granting the deployer SP a subscription-
                         scoped custom RBAC role for the purge action (see
                         scripts/self-deploy.sh) — that Azure resource type
                         has no resource-group-scoped equivalent.
  EOT
  type        = bool
  default     = false
}

variable "region" {
  description = "Azure region (e.g. northeurope). Must match the resource group's region."
  type        = string
}

variable "env_name" {
  description = "Environment slug (e.g. client1, qa, prod). Used in resource names and tags."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]+$", var.env_name))
    error_message = "env_name must be lowercase letters and numbers only -- it's baked into the ACR name (alphanumeric only, no hyphens/underscores) and the Terraform state storage account name (lowercase alphanumeric only) via scripts/init-state-backend.sh."
  }
}

variable "resource_group_name" {
  description = "Pre-existing resource group (created out-of-band by scripts/init-state-backend.sh)."
  type        = string
}

# Read by the scripts, not by Terraform: it decides the deployer's role on
# the resource group (scripts/self-deploy.sh), which Terraform only uses.
# tflint-ignore: terraform_unused_declarations
variable "shared_resource_group" {
  description = <<-EOT
    true lets self-deploy.sh deploy into a resource_group_name that already
    holds other resources. The deployer then gets a role limited to the
    resource types Ekai creates (and to assigning the roles Terraform
    assigns) instead of Owner on the group. Azure can't limit it to the
    resources it created, though: it can still change other resources of
    those types in the group, so a group of its own is the safer choice.
    In a shared group, self-deploy-destroy.sh removes only what Ekai
    created, never the group.
  EOT
  type        = bool
  default     = false
  nullable    = false
}

variable "dns_zone" {
  description = "DNS zone for this env (e.g. client1.ekai.ai). Created by the bootstrap submodule when manage_dns_zone = true."
  type        = string

  validation {
    condition     = can(regex("^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z]{2,63}$", var.dns_zone))
    error_message = "dns_zone must be a real domain you control (e.g. ekai.example.com) -- every app hostname and the TLS certificate are built on it."
  }
}

variable "secrets_name" {
  description = "Master Key Vault secret name holding DB credentials + (non-self-service only) argocd_admin_password_plain/github_token/username/email. Defaults to \"ekai-<env_name>\"."
  type        = string
  default     = null
}

variable "key_vault_name" {
  description = "Key Vault name to create. Globally unique within Azure, max 24 chars. Defaults to a name folding in env_name + the subscription ID (truncated to fit) so two self-service subscriptions never collide on the same name."
  type        = string
  default     = null
}

variable "namespace" {
  description = "K8s namespace where app workloads run."
  type        = string
  default     = "ekai-saas"
}

variable "argocd_ingress_host" {
  description = "Hostname for the ArgoCD ingress / the ArgoCD Terraform provider's connection target. Defaults to \"argocd.<dns_zone>\" when omitted."
  type        = string
  default     = null
}

variable "tls_name" {
  description = "Name of the Kubernetes Secret holding the wildcard TLS certificate, which reflector copies into the app and ArgoCD namespaces. Defaults to \"<env_name>-ekai-wildcard-tls\"."
  type        = string
  default     = null
}

variable "tls" {
  description = <<-EOT
    Where the wildcard certificate for *.<dns_zone> comes from -- see the repo
    root's variable of the same name. Here, tls.source = "file" takes file
    paths instead of PEM content: cert_file (the certificate followed by its
    intermediate certificate(s)) and key_file (its unencrypted private key),
    absolute or relative to the repo root.
  EOT
  type = object({
    source                     = optional(string, "letsencrypt")
    key_vault_id               = optional(string)
    key_vault_certificate_name = optional(string)
    cert_file                  = optional(string)
    key_file                   = optional(string)
  })
  default  = {}
  nullable = false

  validation {
    condition     = contains(["letsencrypt", "key_vault", "file"], var.tls.source)
    error_message = "tls.source must be \"letsencrypt\", \"key_vault\" or \"file\"."
  }

  validation {
    condition = var.tls.source != "key_vault" || (
      can(regex("(?i)^/subscriptions/[0-9a-f-]{36}/resourceGroups/[^/]+/providers/Microsoft\\.KeyVault/vaults/[a-z0-9-]{3,24}$", var.tls.key_vault_id))
      && can(regex("^[0-9A-Za-z-]{1,127}$", var.tls.key_vault_certificate_name))
    )
    error_message = "tls.source = \"key_vault\" needs tls.key_vault_id (the vault's resource ID, /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.KeyVault/vaults/<name>) and tls.key_vault_certificate_name (the certificate's name in that vault)."
  }

  validation {
    condition     = var.tls.source != "file" || (try(trimspace(var.tls.cert_file), "") != "" && try(trimspace(var.tls.key_file), "") != "")
    error_message = "tls.source = \"file\" needs tls.cert_file and tls.key_file: paths to the PEM certificate (followed by its intermediates) and its private key, absolute or relative to the repo root."
  }
}

variable "rbac_principal_ids" {
  description = "Extra objectIds (additional admins/SPs) granted Key Vault Secrets Officer + DNS Zone Contributor on top of the deploying caller, which always gets both."
  type        = list(string)
  default     = []
}

# --- CI/CD provider ---
variable "cicd_provider" {
  description = <<-EOT
    CI/CD provider for building and pushing Docker images.
      github_actions — GitHub Actions workflows with OIDC → Entra app. Client
                       must pre-seed the master Key Vault secret (see
                       modules/cluster's file header for the two-step apply
                       this now requires).
      none           — self-service client mode: no CI at all. This is the
                       primary mode this repo is built for.
  EOT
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

# --- bootstrap (DNS zone, RBAC) ---

variable "manage_dns_zone" {
  description = "If true, the bootstrap submodule creates the DNS zone. Set false when the zone already exists."
  type        = bool
  default     = true
}

# --- cluster (VNet, AKS, PostgreSQL, Key Vault, ACR) ---

variable "vnet_cidr" {
  description = "Address space of the VNet created when network.vnet_id is unset (CIDR)."
  type        = string
  default     = "10.0.0.0/16"
}

variable "pub_sub_1_a_cidr" {
  description = "Public subnet of the created VNet (CIDR). Unused with network.vnet_id."
  type        = string
  default     = "10.0.1.0/24"
}

variable "pri_sub_1_cidr" {
  description = "AKS node subnet of the created VNet (CIDR). Unused with network.vnet_id."
  type        = string
  default     = "10.0.4.0/22"
}

variable "pri_sub_2_cidr" {
  description = "PostgreSQL subnet of the created VNet, delegated to Flexible Server (CIDR). Unused with network.vnet_id."
  type        = string
  default     = "10.0.8.0/22"
}

variable "pri_sub_3_cidr" {
  description = "Spare private subnet of the created VNet (CIDR). Unused with network.vnet_id."
  type        = string
  default     = "10.0.16.0/22"
}

variable "network" {
  description = <<-EOT
    The network AKS and PostgreSQL go in. Every field is optional; the
    defaults are what every install so far has.
      vnet_id -- your own VNet, instead of a VNet created from the CIDRs
        above. It has to be in subscription_id and `region` (it can be in
        another resource group). AKS and PostgreSQL go in two of its subnets,
        either ones you already have or two created here:
      aks_subnet_id, postgres_subnet_id -- two existing subnets of vnet_id.
        postgres_subnet_id has to be delegated to
        Microsoft.DBforPostgreSQL/flexibleServers and hold nothing else; and
        aks_subnet_id needs an address for every node and, with classic Azure
        CNI, every pod (31 per node, at the node pools' maximum plus upgrade
        surge -- a /23 for the default counts).
      aks_subnet_cidr, postgres_subnet_cidr -- instead of the two IDs: free
        ranges of vnet_id for two subnets created here (<cluster_name>-nodes
        and <cluster_name>-postgres, the second delegated to PostgreSQL), and
        deleted again on destroy. Same sizes as above; PostgreSQL's at most a
        /28.
        Either way AKS gets its own managed identity with Network Contributor
        on its subnet.
      postgres_private_dns_zone_id -- with vnet_id: an existing private DNS
        zone (e.g. a central one in a hub) for the PostgreSQL server's
        address, instead of one created in the env's resource group. Its name
        ends in .postgres.database.azure.com, and something has to answer for
        it inside the VNet: a link from the zone to the VNet, or DNS servers
        that forward to Azure DNS where it is linked. Can be in another
        resource group or subscription.
      plugin_mode -- "" (Azure CNI: pods get VNet addresses) or "overlay" (Azure
        CNI Overlay: pods get addresses from pod_cidr, outside the VNet, so the
        subnet only needs one per node).
      pod_cidr -- overlay only.
      service_cidr, dns_service_ip -- the cluster's internal service range and
        its DNS address in it. Neither range may overlap the VNet, or networks
        it's peered with.
    All of these are for a new install: changing them on an existing one
    recreates the cluster, and self-deploy.sh refuses that plan.
  EOT
  type = object({
    vnet_id                      = optional(string)
    aks_subnet_id                = optional(string)
    postgres_subnet_id           = optional(string)
    aks_subnet_cidr              = optional(string)
    postgres_subnet_cidr         = optional(string)
    postgres_private_dns_zone_id = optional(string)
    plugin_mode                  = optional(string, "")
    pod_cidr                     = optional(string, "10.244.0.0/16")
    service_cidr                 = optional(string, "10.1.0.0/16")
    dns_service_ip               = optional(string, "10.1.0.10")
  })
  default  = {}
  nullable = false

  validation {
    condition     = var.network.vnet_id == null || can(regex("(?i)^/subscriptions/[0-9a-f-]{36}/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+$", var.network.vnet_id))
    error_message = "network.vnet_id must be a VNet's resource ID: /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Network/virtualNetworks/<name>."
  }

  validation {
    condition     = var.network.vnet_id == null || try(lower(split("/", var.network.vnet_id)[2]) == lower(var.subscription_id), false)
    error_message = "network.vnet_id is in another subscription. The VNet has to be in subscription_id (${var.subscription_id}), the one everything else is deployed into."
  }

  validation {
    condition = var.network.vnet_id != null || alltrue([
      for v in [var.network.aks_subnet_id, var.network.postgres_subnet_id, var.network.aks_subnet_cidr, var.network.postgres_subnet_cidr] : v == null
    ])
    error_message = "network.aks_subnet_id, postgres_subnet_id, aks_subnet_cidr and postgres_subnet_cidr only go with network.vnet_id. Without your own VNet, leave them unset."
  }

  validation {
    condition = var.network.vnet_id == null || (
      var.network.aks_subnet_cidr == null && var.network.postgres_subnet_cidr == null
      ? alltrue([for s in [var.network.aks_subnet_id, var.network.postgres_subnet_id] :
        try(startswith(lower(s), "${lower(var.network.vnet_id)}/subnets/") && length(split("/", s)) == 11, false)
      ]) && try(lower(var.network.aks_subnet_id) != lower(var.network.postgres_subnet_id), false)
      : var.network.aks_subnet_id == null && var.network.postgres_subnet_id == null
      && var.network.aks_subnet_cidr != null && var.network.postgres_subnet_cidr != null
    )
    error_message = "With network.vnet_id, set either network.aks_subnet_id and network.postgres_subnet_id (two different existing subnets of that VNet, <vnet_id>/subnets/<name>), or network.aks_subnet_cidr and network.postgres_subnet_cidr (two free ranges of it, for subnets created here) -- not a mix."
  }

  validation {
    # A mix (only one range set) is left to the validation above.
    condition = var.network.aks_subnet_cidr == null || var.network.postgres_subnet_cidr == null || try(
      alltrue([for c in [var.network.aks_subnet_cidr, var.network.postgres_subnet_cidr] : can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/[0-9]{1,2}$", c))])
      && cidrhost(var.network.aks_subnet_cidr, 0) == split("/", var.network.aks_subnet_cidr)[0]
      && cidrhost(var.network.postgres_subnet_cidr, 0) == split("/", var.network.postgres_subnet_cidr)[0]
      && tonumber(split("/", var.network.postgres_subnet_cidr)[1]) <= 28
      && cidrhost("${split("/", var.network.aks_subnet_cidr)[0]}/${min(tonumber(split("/", var.network.aks_subnet_cidr)[1]), tonumber(split("/", var.network.postgres_subnet_cidr)[1]))}", 0)
      != cidrhost("${split("/", var.network.postgres_subnet_cidr)[0]}/${min(tonumber(split("/", var.network.aks_subnet_cidr)[1]), tonumber(split("/", var.network.postgres_subnet_cidr)[1]))}", 0),
      false
    )
    error_message = "network.aks_subnet_cidr and network.postgres_subnet_cidr have to be IPv4 network addresses in CIDR form (e.g. 10.50.32.0/22, not 10.50.33.0/22) that don't overlap, and postgres_subnet_cidr a /28 or bigger."
  }

  validation {
    condition     = var.network.postgres_private_dns_zone_id == null || can(regex("(?i)^/subscriptions/[0-9a-f-]{36}/resourceGroups/[^/]+/providers/Microsoft\\.Network/privateDnsZones/[^/]+\\.postgres\\.database\\.azure\\.com$", var.network.postgres_private_dns_zone_id))
    error_message = "network.postgres_private_dns_zone_id must be a private DNS zone's resource ID, and the zone's name has to end in .postgres.database.azure.com: /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Network/privateDnsZones/<name>.postgres.database.azure.com."
  }

  validation {
    condition     = var.network.postgres_private_dns_zone_id == null || var.network.vnet_id != null
    error_message = "network.postgres_private_dns_zone_id needs network.vnet_id: with the VNet created here, the zone is created here too. Set your VNet and subnets as well, or leave the zone unset."
  }

  validation {
    condition     = contains(["", "overlay"], var.network.plugin_mode)
    error_message = "network.plugin_mode must be \"\" (Azure CNI) or \"overlay\" (Azure CNI Overlay)."
  }

  validation {
    condition = try(
      cidrhost("${var.network.dns_service_ip}/${split("/", var.network.service_cidr)[1]}", 0) == cidrhost(var.network.service_cidr, 0)
      && !contains([cidrhost(var.network.service_cidr, 0), cidrhost(var.network.service_cidr, 1)], var.network.dns_service_ip),
      false
    )
    error_message = "network.dns_service_ip must be an address inside network.service_cidr (a CIDR like 10.1.0.0/16), other than its first two."
  }

  validation {
    condition     = try(tonumber(split("/", var.network.service_cidr)[1]) >= 13 && tonumber(split("/", var.network.service_cidr)[1]) <= 28, false)
    error_message = "network.service_cidr has to be between a /13 and a /28: AKS takes a service range smaller than a /12, and it has to fit dns_service_ip."
  }

  validation {
    condition     = var.network.plugin_mode != "overlay" || try(tonumber(split("/", var.network.pod_cidr)[1]) <= 24, false)
    error_message = "With plugin_mode = \"overlay\", network.pod_cidr has to be at least a /24: overlay gives every node a /24 of it."
  }

  validation {
    condition = var.network.plugin_mode != "overlay" || var.network.vnet_id == null || try(alltrue([
      # A created subnet is named <cluster_name>-nodes (modules/vnet).
      for i in [4, 8, 10] : length(split("/", coalesce(var.network.aks_subnet_id, "${var.network.vnet_id}/subnets/${coalesce(var.cluster_name, "ekai-saas-aks-${var.env_name}")}-nodes"))[i]) <= 63
    ]), false)
    error_message = "With plugin_mode = \"overlay\", the names of the AKS subnet's resource group, VNet and subnet (in network.aks_subnet_id; with created subnets, network.vnet_id's and <cluster_name>-nodes) have to be 63 characters or fewer: AKS uses them as Kubernetes labels."
  }

  validation {
    condition = var.network.plugin_mode != "overlay" || try(
      cidrhost("${split("/", var.network.pod_cidr)[0]}/${min(tonumber(split("/", var.network.pod_cidr)[1]), tonumber(split("/", var.network.service_cidr)[1]))}", 0)
      != cidrhost("${split("/", var.network.service_cidr)[0]}/${min(tonumber(split("/", var.network.pod_cidr)[1]), tonumber(split("/", var.network.service_cidr)[1]))}", 0),
      false
    )
    error_message = "With plugin_mode = \"overlay\", network.pod_cidr must be a CIDR (like 10.244.0.0/16) that doesn't overlap network.service_cidr."
  }
}

variable "cluster_name" {
  type        = string
  description = "AKS cluster name. Defaults to \"ekai-saas-aks-<env_name>\"."
  default     = null
}

variable "cluster_version" {
  type        = string
  description = "Kubernetes version. Null (the default) uses AKS's default version for the region when the cluster is created. Later changes are ignored -- upgrade AKS itself."
  default     = null
}

variable "sku_tier" {
  description = "AKS pricing tier -- \"Standard\" (99.95% financially-backed SLA, recommended for production) or \"Free\" (no SLA, cheaper for short-lived dev/test clusters)."
  type        = string
  default     = "Standard"
}

variable "zones" {
  description = "Availability zones for both AKS node pools -- spreads nodes so a single zone outage doesn't take the whole pool down. The PostgreSQL server goes in the first and its HA standby in the second. Defaults to all three; not every Azure region supports availability zones, and a subscription can be limited to some of them -- set to [] for a region without zones (an unsupported zone number fails the apply outright, it does not silently fall back). preflight.sh checks them against what the subscription can use."
  type        = list(string)
  default     = ["1", "2", "3"]
}

variable "vm_size" {
  type        = string
  description = "VM SKU for the system node pool."
  default     = "Standard_D2as_v5"
}

variable "system_node_pool_min_count" {
  description = "Min nodes for the system pool (critical kube-system addons only)."
  type        = number
  default     = 1
}

variable "system_node_pool_max_count" {
  description = "Max nodes for the system pool."
  type        = number
  default     = 3
}

variable "app_vm_size" {
  type        = string
  description = "VM SKU for the app (user) node pool where all workloads run."
  default     = "Standard_D4as_v5"
}

variable "app_node_pool_min_count" {
  description = "Min nodes for the app pool."
  type        = number
  default     = 2
}

variable "app_node_pool_max_count" {
  description = "Max nodes for the app pool."
  type        = number
  default     = 6
}

variable "log_analytics_workspace_name" {
  type        = string
  description = "Log Analytics workspace for AKS monitoring. Defaults to \"ekaiaksworkspace-<env_name>\"."
  default     = null
}

variable "postgresql_version" {
  description = "PostgreSQL Flexible Server major version (e.g. 15)."
  type        = string
  default     = "15"
}

variable "postgres_flexible_server_sku_name" {
  description = "PostgreSQL Flexible Server SKU. Burstable doesn't support HA, so use it only with enable_ha = false."
  type        = string
  default     = "GP_Standard_D2s_v3"
}

variable "postgres_flexible_server_storage_mb" {
  description = "PostgreSQL Flexible Server storage size in MB."
  type        = number
  default     = 65536
}

variable "enable_ha" {
  description = "Enable PostgreSQL zone-redundant HA (standby in a different availability zone). Requires a General Purpose/Memory Optimized SKU -- not available on Burstable. Defaults to true -- this repo is for production client deployments; set false for a cheaper non-prod env (alongside a Burstable postgres_flexible_server_sku_name). Needs at least two zones."
  type        = bool
  default     = true

  validation {
    condition     = !var.enable_ha || length(distinct(var.zones)) != 1
    error_message = "enable_ha = true puts the PostgreSQL standby in a second zone, but zones = ${jsonencode(var.zones)} has only one. Set enable_ha = false, or add a zone the subscription can use."
  }
}

variable "geo_redundant_backup_enabled" {
  description = "Copy PostgreSQL backups to the paired region, protecting against a full primary-region outage. Roughly doubles backup storage cost. Defaults to true for the same reason as enable_ha."
  type        = bool
  default     = true
}

variable "create_acr" {
  description = "When true, creates a new ACR and grants AcrPull to the AKS kubelet. When false, uses the existing registry specified by existing_acr_name — no new registry is created."
  type        = bool
  default     = true
}

variable "existing_acr_name" {
  description = "Required when create_acr = false. Name of the existing ACR to use (must be in the same resource group)."
  type        = string
  default     = null
}

variable "ecr_mirror" {
  description = <<-EOT
    Copy Ekai's public ECR registry (source) into the ACR, under
    ekai-<env_name>-mirror/. On by default. When enabled, a CronJob in the
    cluster copies it on schedule (a cron expression, in UTC) with
    `az acr import`: the app images at each tag in image_tags, and every
    ekai-saas chart version. The pods, ArgoCD (the chart) and ArgoCD Image
    Updater then pull from the ACR instead of public.ecr.aws. image_tags
    must include "latest", and cicd's image_tag must be one of them. The first
    apply waits for one copy to finish. source must be a public ECR
    registry alias (public.ecr.aws/<alias>), read without credentials.
  EOT
  type = object({
    enabled    = optional(bool, true)
    source     = optional(string, "public.ecr.aws/s7m9t1b0")
    schedule   = optional(string, "0 */4 * * *")
    image_tags = optional(list(string), ["latest"])
  })
  default  = {}
  nullable = false

  validation {
    condition     = can(regex("^public\\.ecr\\.aws/[a-z0-9][a-z0-9._-]*$", var.ecr_mirror.source))
    error_message = "ecr_mirror.source must be a public ECR registry alias such as \"public.ecr.aws/s7m9t1b0\": no scheme, no repository path, no trailing slash."
  }

  validation {
    condition     = length(split(" ", trimspace(var.ecr_mirror.schedule))) == 5
    error_message = "ecr_mirror.schedule must be a cron expression with 5 fields, such as \"0 */4 * * *\"."
  }

  validation {
    condition     = length(var.ecr_mirror.image_tags) > 0 && alltrue([for t in var.ecr_mirror.image_tags : can(regex("^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$", t))])
    error_message = "ecr_mirror.image_tags must list at least one image tag, such as \"latest\"."
  }

  # ArgoCD Image Updater watches the latest tag of every app image
  # (modules/microservices_CD), so the mirror must copy it.
  validation {
    condition     = contains(var.ecr_mirror.image_tags, "latest")
    error_message = "ecr_mirror.image_tags must include \"latest\": ArgoCD Image Updater watches that tag in the mirror."
  }
}

# --- platform (nginx-ingress, cert-manager, ESO, ArgoCD, Redis, Neo4j) ---

variable "argocd_namespace" {
  description = "Kubernetes namespace ArgoCD is installed in."
  type        = string
  default     = "argocd"
}

variable "argocd_admin_password_hashed" {
  description = "Bcrypt-hashed ArgoCD admin password. Ignored when cicd_provider = \"none\" — generated directly instead."
  type        = string
  sensitive   = true
  default     = ""
}

variable "acme_email" {
  description = "Email address registered with Let's Encrypt for certificate expiry notifications. Required when tls.source = \"letsencrypt\" (the default), ignored otherwise."
  type        = string
  default     = null

  validation {
    condition     = var.tls.source != "letsencrypt" || (var.acme_email != "REPLACE_ME" && can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.acme_email)))
    error_message = "acme_email must be a real email address when tls.source is \"letsencrypt\" (the default) -- got nothing, the literal placeholder \"REPLACE_ME\", or something that doesn't look like an email."
  }
}

variable "cluster_issuer_name" {
  description = "Which ClusterIssuer the wildcard Certificate uses — \"letsencrypt-prod\" (default, a real browser-trusted cert) or \"letsencrypt-staging\" to avoid Let's Encrypt's production rate limit during repeated apply/destroy test cycles. tls.source = \"letsencrypt\" only."
  type        = string
  default     = "letsencrypt-prod"
}

variable "charts" {
  description = "Helm chart versions for the platform charts below. Pinned so every install and re-apply gets the version tested here -- an unpinned chart moves to the newest release on the next apply. Change one only to upgrade that chart on purpose."
  type = object({
    argo_cd              = optional(string, "10.20.6")
    argocd_image_updater = optional(string, "1.5.1")
    cert_manager         = optional(string, "1.14.2")
    ingress_nginx        = optional(string, "4.15.1")
    reflector            = optional(string, "10.0.81")
  })
  default  = {}
  nullable = false

  validation {
    condition     = alltrue([for name, version in var.charts : can(regex("^v?[0-9]+\\.[0-9]+\\.[0-9]+", version))])
    error_message = "Each charts version must be a full chart version, like \"10.20.4\". A partial one like \"10.20\" would only fail at apply, when Helm can't find it."
  }
}

variable "redis_namespace" {
  description = "Kubernetes namespace Redis is installed in."
  type        = string
  default     = "redis"
}

variable "redis_chart_version" {
  description = "Bitnami Redis Helm chart version. 24.1.0+ bundles the RediSearch/RedisJSON modules in Bitnami's own image (see modules/redis)."
  type        = string
  default     = "24.1.0"
}

variable "reloader_chart_version" {
  description = "Stakater Reloader Helm chart version — auto-restarts pods when K8s Secrets change"
  type        = string
  default     = "1.2.0"
}

variable "eso_chart_version" {
  description = "External Secrets Operator Helm chart version."
  type        = string
  default     = "0.10.7"
}

variable "redis_replica_count" {
  description = "Number of Redis read replicas alongside the master."
  type        = number
  default     = 3
}

variable "redis_persistence_size" {
  description = "Size of each Redis persistent volume (e.g. 8Gi)."
  type        = string
  default     = "8Gi"
}

variable "redis_storage_class" {
  description = "StorageClass for the Redis persistent volumes."
  type        = string
  default     = "managed-premium"
}

variable "redis_metrics_enabled" {
  description = "Enable the Redis chart's Prometheus metrics exporter."
  type        = bool
  default     = false
}

variable "redis_network_policy_enabled" {
  description = "Create the Redis chart's NetworkPolicy."
  type        = bool
  default     = true
}

# --- Neo4j ---
variable "neo4j_namespace" {
  description = "Kubernetes namespace Neo4j is installed in."
  type        = string
  default     = "neo4j"
}

variable "neo4j_chart_version" {
  description = "Neo4j Helm chart version."
  type        = string
  default     = "5.26.0"
}

variable "neo4j_storage_size" {
  description = "Size of the Neo4j data volume (e.g. 20Gi)."
  type        = string
  default     = "20Gi"
}

variable "neo4j_storage_class" {
  description = "StorageClass for the Neo4j data volume. null uses AKS's default StorageClass. A PVC's class can't change after it's created, so don't set this on an install that already has one."
  type        = string
  default     = null
}

variable "neo4j_memory_request" {
  description = "Memory request for the Neo4j pod (e.g. 2Gi)."
  type        = string
  default     = "2Gi"
}

variable "neo4j_memory_limit" {
  description = "Memory limit for the Neo4j pod (e.g. 4Gi)."
  type        = string
  default     = "4Gi"
}

variable "neo4j_cpu_request" {
  description = "CPU request for the Neo4j pod (e.g. 500m)."
  type        = string
  default     = "500m"
}

variable "neo4j_cpu_limit" {
  description = "CPU limit for the Neo4j pod (cores, e.g. 2)."
  type        = string
  default     = "2"
}

variable "secret_value_overrides" {
  description = "Escape hatch for any key in the master Key Vault secret (cicd_provider = \"none\" only) that doesn't have its own dedicated variable — merged on top of every computed/default value, so it wins on conflicts."
  type        = map(string)
  default     = {}
}
