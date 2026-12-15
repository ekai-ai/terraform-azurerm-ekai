locals {
  overlay = var.network.plugin_mode == "overlay"

  # The ranges the cluster uses inside itself, which must not overlap the
  # VNet; and the ranges AKS refuses for those and for the VNet, listed under
  # Prerequisites in https://learn.microsoft.com/en-us/azure/aks/configure-kubenet
  # (link-local, two ranges AKS uses internally, and TEST-NET-1).
  cluster_ranges      = compact([var.network.service_cidr, local.overlay ? var.network.pod_cidr : ""])
  aks_reserved_ranges = ["169.254.0.0/16", "172.30.0.0/16", "172.31.0.0/16", "192.0.2.0/24"]
  range_pairs = concat(
    [for p in setproduct(local.cluster_ranges, var.vnet_address_space) : { range = p[0], other = "the VNet's ${p[1]}", cidr = p[1] }],
    [for p in setproduct(concat(local.cluster_ranges, var.vnet_address_space), local.aks_reserved_ranges) : { range = p[0], other = "AKS's reserved ${p[1]}", cidr = p[1] }],
  )
  # Two IPv4 ranges overlap when they're the same network at the shorter of
  # their two prefix lengths.
  overlapping_ranges = [
    for p in local.range_pairs : "${p.range} overlaps ${p.other}"
    if cidrhost("${split("/", p.range)[0]}/${min(tonumber(split("/", p.range)[1]), tonumber(split("/", p.cidr)[1]))}", 0)
    == cidrhost("${split("/", p.cidr)[0]}/${min(tonumber(split("/", p.range)[1]), tonumber(split("/", p.cidr)[1]))}", 0)
  ]

  # Nodes at the autoscalers' maximum plus the upgrade surge below (60% on
  # the system pool, 50% on apps). Classic Azure CNI gives every pod a
  # subnet IP -- AKS's default 30 pods per node, plus the node's own; overlay
  # needs just the node's.
  max_nodes         = var.system_node_pool_max_count + ceil(var.system_node_pool_max_count * 0.6) + var.app_node_pool_max_count + ceil(var.app_node_pool_max_count * 0.5)
  subnet_ips_needed = local.overlay ? local.max_nodes : local.max_nodes * 31
  # The first IPv4 range: a dual-stack subnet can list its IPv6 range first.
  aks_subnet_ipv4      = try([for p in var.subnet_prefixes : p if !strcontains(p, ":")][0], var.subnet_prefixes[0])
  subnet_ips_available = pow(2, 32 - tonumber(split("/", local.aks_subnet_ipv4)[1])) - 5 # Azure keeps 5 per subnet
}

# A subnet in the client's VNet: AKS gets its own identity with Network
# Contributor on that one subnet, granted before the cluster exists --
# Microsoft's order for a VNet AKS doesn't own. (In a VNet this module
# creates, the cluster's system-assigned identity is enough, as before.)
resource "azurerm_user_assigned_identity" "control_plane" {
  count               = var.byo_vnet ? 1 : 0
  name                = "${var.env_name}-aks-uami"
  resource_group_name = var.resource_group_name
  location            = var.region
  tags                = var.tags
}

resource "azurerm_role_assignment" "control_plane_subnet" {
  count                = var.byo_vnet ? 1 : 0
  scope                = var.subnet_id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.control_plane[0].principal_id
  # Created in this apply; Entra can take a minute to show it.
  skip_service_principal_aad_check = true
}

# AKS checks the identity's rights on the subnet when it creates the cluster,
# and a new role assignment takes a while to apply.
resource "time_sleep" "control_plane_subnet_role" {
  count           = var.byo_vnet ? 1 : 0
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.control_plane_subnet]
}

resource "azurerm_kubernetes_cluster" "aks" {
  name                = var.cluster_name
  location            = var.region
  resource_group_name = var.resource_group_name
  dns_prefix          = var.cluster_name
  kubernetes_version  = var.cluster_version
  # AKS's default "Free" tier has no control-plane SLA; var.sku_tier defaults
  # to "Standard" (99.95% SLA) for production installs.
  sku_tier                = var.sku_tier
  private_cluster_enabled = false
  # node_resource_group is deliberately unset: a custom name makes the
  # deployer create it, which needs subscription-scope resourceGroups/write,
  # and the deployer only has rights on its one resource group.
  workload_identity_enabled        = true
  oidc_issuer_enabled              = true
  open_service_mesh_enabled        = false
  image_cleaner_enabled            = true
  azure_policy_enabled             = false
  http_application_routing_enabled = false
  image_cleaner_interval_hours     = 24



  default_node_pool {
    name    = "system"
    vm_size = var.vm_size
    # CriticalAddonsOnly taint: everything but kube-system runs on "apps".
    only_critical_addons_enabled = true
    vnet_subnet_id               = var.subnet_id
    os_disk_size_gb              = 64
    host_encryption_enabled      = false
    node_public_ip_enabled       = false
    max_count                    = var.system_node_pool_max_count
    min_count                    = var.system_node_pool_min_count
    auto_scaling_enabled         = true
    temporary_name_for_rotation  = "systemtemp"
    # Spreads nodes across zones. Must be [] in regions without zone support:
    # an unsupported zone fails the apply.
    zones = var.zones
    upgrade_settings {
      max_surge = "60%"
    }
    tags = var.tags
  }

  identity {
    type         = var.byo_vnet ? "UserAssigned" : "SystemAssigned"
    identity_ids = var.byo_vnet ? [azurerm_user_assigned_identity.control_plane[0].id] : null
  }

  tags = var.tags

  # Changing any of these later replaces the cluster (self-deploy.sh refuses
  # such a plan), so they're settings for a new install.
  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = local.overlay ? "overlay" : null
    network_policy      = "calico"
    pod_cidr            = local.overlay ? var.network.pod_cidr : null
    service_cidr        = var.network.service_cidr
    dns_service_ip      = var.network.dns_service_ip
    load_balancer_sku   = "standard"
  }

  oms_agent {
    log_analytics_workspace_id      = var.log_analytics_workspace_id
    msi_auth_for_monitoring_enabled = true

  }

  # The ERD workers share a ReadWriteMany azurefile-csi volume (an Azure Disk
  # can attach to one node only). Pinned explicitly rather than relying on
  # AKS's default.
  storage_profile {
    file_driver_enabled = true
  }
  workload_autoscaler_profile {
    keda_enabled                    = true
    vertical_pod_autoscaler_enabled = false

  }

  # The cluster autoscaler owns node_count.
  lifecycle {
    ignore_changes = [
      default_node_pool[0].node_count,
      kubernetes_version,
    ]

    precondition {
      condition     = length(local.overlapping_ranges) == 0
      error_message = "Address ranges overlap: ${join("; ", local.overlapping_ranges)}. Pick a network.service_cidr (and, with overlay, network.pod_cidr) outside the VNet's address space and AKS's reserved ranges (${join(", ", local.aks_reserved_ranges)}); a VNet inside a reserved range can't be used for AKS at all."
    }

    # Only for a client's subnet: a VNet this module creates was sized for the
    # defaults, and installs that raised the node counts since have been
    # running fine.
    precondition {
      condition     = !var.byo_vnet || local.subnet_ips_available >= local.subnet_ips_needed
      error_message = "network.aks_subnet_id (${local.aks_subnet_ipv4}) has ${local.subnet_ips_available} usable addresses, but up to ${local.max_nodes} nodes (autoscaler maximum plus upgrade surge) need ${local.subnet_ips_needed}${local.overlay ? "" : " -- 31 each with classic Azure CNI"}. Use a bigger subnet, lower the node pool maximums${local.overlay ? "" : ", or set network.plugin_mode = \"overlay\""}."
    }

    # Overlay gives every node a /24 of the pod range.
    precondition {
      condition     = !local.overlay || pow(2, 24 - tonumber(split("/", var.network.pod_cidr)[1])) >= local.max_nodes
      error_message = "network.pod_cidr (${var.network.pod_cidr}) has room for ${floor(pow(2, 24 - tonumber(split("/", var.network.pod_cidr)[1])))} nodes -- overlay gives each one a /24 -- but the node pools can grow to ${local.max_nodes} (autoscaler maximum plus upgrade surge). Use a bigger pod range: a /20 holds 16."
    }
  }

  depends_on = [time_sleep.control_plane_subnet_role]
}

# All workloads, platform tools and apps, run here, apart from the system pool.
resource "azurerm_kubernetes_cluster_node_pool" "apps" {
  name                   = "apps"
  kubernetes_cluster_id  = azurerm_kubernetes_cluster.aks.id
  mode                   = "User"
  vm_size                = var.app_vm_size
  vnet_subnet_id         = var.subnet_id
  os_disk_size_gb        = 128
  node_public_ip_enabled = false
  max_count              = var.app_node_pool_max_count
  min_count              = var.app_node_pool_min_count
  auto_scaling_enabled   = true
  zones                  = var.zones
  node_labels = {
    "workload" = "app"
  }
  upgrade_settings {
    max_surge = "50%"
  }
  tags = var.tags

  lifecycle {
    ignore_changes = [node_count]
  }
}
resource "azurerm_monitor_diagnostic_setting" "settings" {
  name                       = "${var.env_name}-aks-DiagnosticsSettings"
  target_resource_id         = azurerm_kubernetes_cluster.aks.id
  log_analytics_workspace_id = var.log_analytics_workspace_id


  enabled_log {
    category = "kube-apiserver"
  }

  enabled_log {
    category = "kube-audit"
  }

  enabled_log {
    category = "cluster-autoscaler"
  }


  # Azure Monitor adds `metric` blocks server-side after creation.
  lifecycle {
    ignore_changes = [metric, log_analytics_destination_type]
  }
}
# cert-manager's identity for Let's Encrypt DNS01 challenges. Not created when
# the client brings their own certificate: nothing else needs write access to
# the DNS zone from inside the cluster.
resource "azurerm_user_assigned_identity" "cert_manager_uami" {
  count               = var.cert_manager_enabled ? 1 : 0
  name                = "${var.env_name}-cert-uami"
  resource_group_name = var.resource_group_name
  location            = var.region
}
resource "azurerm_federated_identity_credential" "cert_manager" {
  count               = var.cert_manager_enabled ? 1 : 0
  name                = "cert-manager-federation"
  resource_group_name = var.resource_group_name
  issuer              = azurerm_kubernetes_cluster.aks.oidc_issuer_url
  subject             = "system:serviceaccount:cert-manager:cert-manager"
  audience            = ["api://AzureADTokenExchange"]

  parent_id = azurerm_user_assigned_identity.cert_manager_uami[0].id
}

resource "azurerm_role_assignment" "dns_contributor" {
  count                = var.cert_manager_enabled ? 1 : 0
  scope                = var.dns_zone_id
  role_definition_name = "DNS Zone Contributor"
  principal_id         = azurerm_user_assigned_identity.cert_manager_uami[0].principal_id
}

