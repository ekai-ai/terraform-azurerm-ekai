#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# preflight.sh  —  read-only checks before self-deploy.sh creates anything
#
# Usage:  ./scripts/preflight.sh <ENV>
#
# Changes nothing. Checks:
#   - the settings in env/<ENV>.tfvars.json or env/<ENV>.tfvars: every
#     Terraform variable validation, run now instead of mid-deploy
#   - the names Azure makes globally unique: the Terraform state storage
#     account (built from env_name) and the Key Vault -- free, or already
#     this env's own
#   - the resource group: new, this env's own, or empty -- or, holding
#     other resources, allowed only with shared_resource_group = true (and
#     a warning for resources of the types the deployer can then change)
#   - the cluster's internal address ranges against the VNet's and AKS's
#     reserved ones, and with your own VNet (network.vnet_id): that it's in
#     `region`, that the subnets exist, the AKS subnet isn't delegated and
#     has a free address for every node (and pod, with classic Azure CNI),
#     the PostgreSQL subnet is delegated to PostgreSQL and big enough, and
#     your private DNS zone for it (network.postgres_private_dns_zone_id)
#     exists and is linked to the VNet; with
#     warnings for what can stop traffic without failing the deploy: custom
#     DNS servers, a network security group or a default route through a
#     firewall on the AKS subnet, ranges that overlap peered networks
#   - the TLS certificate, when you bring your own (tls.source):
#       file      -- the files exist, the key is unencrypted and belongs to
#                    the certificate, it isn't expired (warns under 30 days),
#                    it covers *.<dns_zone> or every hostname, and the chain
#       key_vault -- the vault exists, uses Azure RBAC and is in this
#                    subscription's tenant; the certificate exists, its key is
#                    exportable, and expiry and hostnames as above (when your
#                    account can read certificates in that vault)
#
# Prints ✓ / ⚠ / ✗ per check and exits 1 if anything is ✗. self-deploy.sh runs
# this first; run it on its own to check settings before a deploy.
#
# Requires: terraform, jq, openssl, and az logged in to the subscription
# (without it, the Azure checks are skipped with a warning).
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <ENV>"
  exit 1
fi
ENV="$1"

for bin in terraform jq openssl; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: '$bin' is required but not installed."; exit 1; }
done

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
# shellcheck source=lib/checks.sh
source "${SCRIPT_DIR}/lib/checks.sh"
# shellcheck source=lib/azure.sh
source "${SCRIPT_DIR}/lib/azure.sh"
# shellcheck source=lib/net.sh
source "${SCRIPT_DIR}/lib/net.sh"
# shellcheck source=lib/tls.sh
source "${SCRIPT_DIR}/lib/tls.sh"

echo "==> Preflight checks for ${ENV}"
cfg_load "${ENV}"
echo "  ✓ settings in ${CFG_FILE} are valid"

DNS_ZONE=$(cfg_get dns_zone)
TLS_SOURCE=$(cfg_get tls.source)
# Every hostname served: the ekai-saas chart's ingress (portal, backend, erd)
# and ArgoCD's.
HOSTS=("portal.${DNS_ZONE}" "backend.${DNS_ZONE}" "erd.${DNS_ZONE}" "$(cfg_get argocd_ingress_host)")

# The two names Azure makes unique across all of Azure, checked before
# anything is created. A name that's already this env's (a re-run) is fine.
check_names() {
  local sub rg region sa kv kv_json kv_rg deleted_location available
  sub=$(cfg_get subscription_id)
  rg=$(cfg_get resource_group_name)
  region=$(cfg_get region)
  sa="ekaiterraform$(cfg_get env_name)"
  kv=$(cfg_get key_vault_name)

  if az storage account show --name "${sa}" --resource-group "${rg}" --subscription "${sub}" >/dev/null 2>&1; then
    check_ok "state storage account ${sa} already exists in ${rg} (a re-run)"
  else
    available=$(az storage account check-name --name "${sa}" --subscription "${sub}" --query nameAvailable -o tsv 2>/dev/null || true)
    case "${available}" in
      true) check_ok "storage account name ${sa} is free" ;;
      false) check_fail "storage account name ${sa} is taken. Storage account names are unique across all of Azure, and this one comes from env_name -- pick a different env_name." ;;
      *) check_warn "couldn't check whether storage account name ${sa} is free (Microsoft.Storage may not be registered in this subscription yet)." ;;
    esac
  fi

  if kv_json=$(az keyvault show --name "${kv}" --subscription "${sub}" -o json 2>/dev/null); then
    kv_rg=$(jq -r '.resourceGroup' <<<"${kv_json}")
    if [[ "$(azure_name_key "${kv_rg}")" == "$(azure_name_key "${rg}")" ]]; then
      check_ok "Key Vault ${kv} already exists in ${rg} (a re-run)"
    else
      check_fail "a Key Vault named ${kv} already exists in resource group ${kv_rg}. Set key_vault_name to another name."
    fi
    return 0
  fi
  deleted_location=$(az keyvault list-deleted --subscription "${sub}" --resource-type vault --query "[?name=='${kv}'] | [0].properties.location" -o tsv 2>/dev/null || true)
  if [[ -n "${deleted_location}" ]]; then
    if [[ "$(azure_name_key "${deleted_location}")" == "$(azure_name_key "${region}")" ]]; then
      check_warn "a deleted Key Vault named ${kv} is still in its soft-delete period. Terraform recovers it, with the secrets it still holds -- if this env was destroyed recently and you want a clean start, purge it first: az keyvault purge --name ${kv}"
    else
      check_fail "a deleted Key Vault named ${kv} is still in its soft-delete period in ${deleted_location}, not ${region}, so it can't be recovered here. Purge it (az keyvault purge --name ${kv}) or set key_vault_name."
    fi
    return 0
  fi
  available=$(az rest --method post --only-show-errors \
    --uri "https://management.azure.com/subscriptions/${sub}/providers/Microsoft.KeyVault/checkNameAvailability?api-version=2022-07-01" \
    --body "{\"name\": \"${kv}\", \"type\": \"Microsoft.KeyVault/vaults\"}" --query nameAvailable -o tsv 2>/dev/null || true)
  case "${available}" in
    true) check_ok "Key Vault name ${kv} is free" ;;
    false) check_fail "Key Vault name ${kv} is taken somewhere else in Azure (vault names are global). Set key_vault_name to another name." ;;
    *) check_warn "couldn't check whether Key Vault name ${kv} is free (Microsoft.KeyVault may not be registered in this subscription yet)." ;;
  esac
}

# The env's resource group: one self-deploy.sh creates is the env's own; one
# that already holds other resources needs shared_resource_group = true, and
# then the deployer gets a role limited to the resource types Ekai creates
# instead of Owner (see lib/azure.sh).
check_resource_group() {
  local sub rg env mode others count names managed
  sub=$(cfg_get subscription_id)
  rg=$(cfg_get resource_group_name)
  env=$(cfg_get env_name)
  if ! mode=$(resource_group_mode "${sub}" "${rg}" "${env}"); then
    check_warn "couldn't look at resource group ${rg}; skipping its checks."
    return 0
  fi
  case "${mode}" in
    new)
      check_ok "resource group ${rg} doesn't exist yet; self-deploy.sh creates it, tagged ${EKAI_MANAGED_TAG}=${env}"
      ;;
    ours | rerun)
      if [[ "${mode}" == "ours" ]]; then
        check_ok "resource group ${rg} was created by self-deploy.sh (a re-run)"
      else
        check_ok "resource group ${rg} already holds this env's Terraform state (a re-run)"
      fi
      # The custom role is only there if an earlier run had the setting --
      # e.g. settings rebuilt by recover-tfvars.sh, which can't know it.
      if ! cfg_bool shared_resource_group &&
        [[ -n "$(az role definition list --subscription "${sub}" --name "$(deployer_role_name "${env}")" --scope "/subscriptions/${sub}/resourceGroups/${rg}" --query '[0].name' -o tsv 2>/dev/null)" ]]; then
        check_warn "an earlier deploy of this env had shared_resource_group = true, and now it isn't set: this run gives the deployer Owner on all of ${rg}. If the group is still shared, set shared_resource_group = true again."
      fi
      ;;
    empty)
      check_ok "resource group ${rg} exists and is empty: it's used as this env's own"
      ;;
    shared)
      if ! others=$(az resource list --subscription "${sub}" --resource-group "${rg}" --query '[].{name: name, type: type}' -o json 2>/dev/null); then
        check_warn "couldn't list what's in resource group ${rg}; skipping its checks."
        return 0
      fi
      count=$(jq 'length' <<<"${others}")
      if ! cfg_bool shared_resource_group; then
        names=$(jq -r '[.[:3][].name] | join(", ")' <<<"${others}")
        [[ ${count} -gt 3 ]] && names="${names}, ..."
        check_fail "resource group ${rg} already holds ${count} other resources (${names}). Use one of its own -- a name that doesn't exist yet, and self-deploy.sh creates it -- or set shared_resource_group = true: the deployer then gets a role limited to the resource types Ekai creates instead of Owner (see PERMISSIONS.md)."
        return 0
      fi
      check_ok "resource group ${rg} also holds ${count} other resources; with shared_resource_group = true the deployer gets a role limited to the resource types Ekai creates, not Owner"
      managed=$(jq -r --argjson actions "${DEPLOYER_ROLE_ACTIONS}" '
        [$actions[] | select(endswith("/*")) | rtrimstr("/*") | ascii_downcase] as $types
        | [.[] | select((.type | ascii_downcase) as $t | any($types[]; . == $t)) | "\(.name) (\(.type))"]
        | join(", ")' <<<"${others}")
      if [[ -n "${managed}" ]]; then
        check_warn "Azure roles can't tell Ekai's resources from others of the same type, so the deployer could also change these: ${managed}. A resource group of its own avoids that."
      fi
      ;;
  esac
}

# The settings holding the cluster's internal ranges: services, and pods
# with overlay (classic Azure CNI gives pods VNet addresses instead).
cluster_range_settings() {
  echo "network.service_cidr"
  if [[ "$(cfg_get network.plugin_mode)" == "overlay" ]]; then
    echo "network.pod_cidr"
  fi
}

# check_ranges <VNet description> <VNet range>...: the cluster's internal
# ranges can't overlap the VNet, and neither those nor the VNet can overlap
# what AKS reserves. modules/aks makes the same check when it plans; this one
# runs before anything is created.
check_ranges() {
  local vnet="$1" key range other found=0
  shift
  for key in $(cluster_range_settings); do
    range=$(cfg_get "${key}")
    for other in "$@"; do
      if cidr_overlap "${range}" "${other}"; then
        check_fail "${key} ${range} overlaps ${other} in ${vnet}. Pick a range outside the VNet."
        found=1
      fi
    done
    for other in ${AKS_RESERVED_RANGES}; do
      if cidr_overlap "${range}" "${other}"; then
        check_fail "${key} ${range} overlaps ${other}, which AKS reserves. Pick another range."
        found=1
      fi
    done
  done
  for range in "$@"; do
    for other in ${AKS_RESERVED_RANGES}; do
      if cidr_overlap "${range}" "${other}"; then
        check_fail "${range} in ${vnet} overlaps ${other}, which AKS reserves, so AKS can't use that VNet."
        found=1
      fi
    done
  done
  if [[ ${found} -eq 0 ]]; then
    check_ok "no overlap between the cluster's internal ranges, ${vnet} and AKS's reserved ranges"
  fi
}

# Your own VNet (network.vnet_id): the checks only Azure's view of the
# network can answer -- where it is, what's already in the subnets, what's
# attached to them. Terraform checks the region and the AKS subnet's size
# again when it plans.
check_network() {
  local sub rg region vnet_id aks_subnet_id pg_subnet_id vnet_rg vnet_name tmp
  local vnet_json usage_json aks_json pg_json location dns peered key range other
  local delegations nsg route_table default_hop prefix sys app max_nodes needed free aks_err
  sub=$(cfg_get subscription_id)
  rg=$(cfg_get resource_group_name)
  region=$(cfg_get region)
  vnet_id=$(cfg_get network.vnet_id)
  aks_subnet_id=$(cfg_get network.aks_subnet_id)
  pg_subnet_id=$(cfg_get network.postgres_subnet_id)
  vnet_rg=$(cut -d/ -f5 <<<"${vnet_id}")
  vnet_name="${vnet_id##*/}"
  tmp=$(mktemp -d)

  echo "  Network: your VNet ${vnet_name} in resource group ${vnet_rg}"
  if ! vnet_json=$(az network vnet show --ids "${vnet_id}" -o json 2>"${tmp}/err"); then
    check_fail "can't read VNet ${vnet_id} -- check network.vnet_id, and that your account can see it ($(head -1 "${tmp}/err"))."
    rm -rf "${tmp:?}"
    return 0
  fi

  location=$(jq -r '.location' <<<"${vnet_json}")
  if [[ "$(azure_name_key "${location}")" == "$(azure_name_key "${region}")" ]]; then
    check_ok "${vnet_name} is in ${region}"
  else
    check_fail "${vnet_name} is in ${location}, but region is ${region}. AKS and PostgreSQL have to be in the VNet's region."
  fi

  # Word-split on purpose: address prefixes have no spaces.
  # shellcheck disable=SC2046
  check_ranges "${vnet_name}" $(jq -r '.addressSpace.addressPrefixes[]' <<<"${vnet_json}")
  peered=$(jq -r '[.virtualNetworkPeerings[]?.remoteAddressSpace.addressPrefixes[]?] | unique | .[]' <<<"${vnet_json}")
  for key in $(cluster_range_settings); do
    range=$(cfg_get "${key}")
    for other in ${peered}; do
      if cidr_overlap "${range}" "${other}"; then
        check_warn "${key} ${range} overlaps ${other}, in a network peered with ${vnet_name}: the cluster can't reach addresses there. If it needs anything there, pick another range."
      fi
    done
  done

  # The database's private DNS zone is linked to the VNet; the VNet's own DNS
  # servers only answer for it if they forward to Azure DNS.
  dns=$(jq -r '.dhcpOptions.dnsServers // [] | join(", ")' <<<"${vnet_json}")
  if [[ -n "$(cfg_get network.postgres_private_dns_zone_id)" ]]; then
    check_postgres_dns_zone "${vnet_id}" "${dns}"
  elif [[ -n "${dns}" ]]; then
    check_warn "${vnet_name} uses its own DNS servers (${dns}). The cluster can only find the PostgreSQL server if they forward *.postgres.database.azure.com to Azure DNS (168.63.129.16)."
  fi

  aks_json=$(jq --arg id "${aks_subnet_id}" '.subnets[]? | select((.id | ascii_downcase) == ($id | ascii_downcase))' <<<"${vnet_json}")
  pg_json=$(jq --arg id "${pg_subnet_id}" '.subnets[]? | select((.id | ascii_downcase) == ($id | ascii_downcase))' <<<"${vnet_json}")

  if [[ -z "${aks_json}" ]]; then
    check_fail "${vnet_name} has no subnet ${aks_subnet_id##*/} -- check network.aks_subnet_id."
  else
    if azure_reserved_subnet "${aks_subnet_id##*/}"; then
      check_fail "${aks_subnet_id##*/} is a name Azure keeps for its own gateways and appliances; AKS can't go in it."
    fi
    delegations=$(jq -r '[.delegations[]?.serviceName] | join(", ")' <<<"${aks_json}")
    if [[ -n "${delegations}" ]]; then
      check_fail "AKS can't use ${aks_subnet_id##*/}: it's delegated to ${delegations}. Pick a subnet without a delegation for network.aks_subnet_id."
    fi

    # Free addresses, on a first install only: on a re-run the cluster's own
    # nodes already hold theirs. Same count as modules/aks: the autoscalers'
    # maximum plus upgrade surge (60% system, 50% apps), times 31 with
    # classic Azure CNI (30 pods per node plus the node).
    if aks_err=$(az aks show --resource-group "${rg}" --name "$(cfg_get cluster_name)" --subscription "${sub}" -o none 2>&1); then
      check_ok "the cluster already exists in ${aks_subnet_id##*/} (a re-run)"
    elif grep -qE 'ResourceNotFound|ResourceGroupNotFound' <<<"${aks_err}"; then
      sys=$(cfg_get system_node_pool_max_count)
      app=$(cfg_get app_node_pool_max_count)
      max_nodes=$((sys + (sys * 6 + 9) / 10 + app + (app + 1) / 2))
      needed=${max_nodes}
      [[ "$(cfg_get network.plugin_mode)" == "overlay" ]] || needed=$((max_nodes * 31))
      # The VNet's usages API: az has no command for it.
      usage_json=$(az rest --method get --url "https://management.azure.com${vnet_id}/usages?api-version=2024-05-01" --query value -o json 2>/dev/null || echo '[]')
      free=$(jq -r --arg id "${aks_subnet_id}" '.[] | select((.id | ascii_downcase) == ($id | ascii_downcase)) | (.limit // empty) - (.currentValue // empty)' <<<"${usage_json}" 2>/dev/null || true)
      if [[ -z "${free}" ]]; then
        check_warn "couldn't read how many addresses are free in ${aks_subnet_id##*/}; the cluster needs up to ${needed}."
      elif [[ ${free} -ge ${needed} ]]; then
        check_ok "${aks_subnet_id##*/} has ${free} free addresses, enough for up to ${max_nodes} nodes"
      elif [[ "$(cfg_get network.plugin_mode)" == "overlay" ]]; then
        check_fail "${aks_subnet_id##*/} has ${free} free addresses, but up to ${max_nodes} nodes (the autoscalers' maximum plus upgrade surge) need one each. Use a bigger subnet or lower the node pool maximums."
      else
        check_fail "${aks_subnet_id##*/} has ${free} free addresses, but up to ${max_nodes} nodes (the autoscalers' maximum plus upgrade surge) need ${needed} -- 31 each with classic Azure CNI. Use a bigger subnet, lower the node pool maximums, or set network.plugin_mode = \"overlay\" (one address per node)."
      fi
    else
      check_warn "couldn't tell whether the cluster exists yet ($(head -1 <<<"${aks_err}")), so the free addresses in ${aks_subnet_id##*/} weren't checked."
    fi

    # AKS leaves a subnet's network security group alone.
    nsg=$(jq -r '.networkSecurityGroup.id // empty' <<<"${aks_json}")
    if [[ -n "${nsg}" ]]; then
      check_warn "${aks_subnet_id##*/} has network security group ${nsg##*/}, which AKS doesn't change. It has to let your users reach the ingress load balancer on TCP 80 and 443 (its IP is known after the deploy), and keep traffic within the VNet allowed."
    fi

    # The default outbound type sends the cluster's traffic out through its
    # load balancer; a default route to a firewall sends it, and the
    # replies to the ingress load balancer, somewhere else.
    route_table=$(jq -r '.routeTable.id // empty' <<<"${aks_json}")
    if [[ -n "${route_table}" ]]; then
      default_hop=$(az network route-table show --ids "${route_table}" --query "routes[?addressPrefix=='0.0.0.0/0'] | [0].nextHopType" -o tsv 2>/dev/null || true)
      if [[ -n "${default_hop}" && "${default_hop}" != "Internet" ]]; then
        check_warn "${aks_subnet_id##*/}'s route table ${route_table##*/} sends 0.0.0.0/0 to ${default_hop}. The cluster sends its outbound traffic, and its replies to ingress traffic, out through its own load balancer, so a firewall in that path breaks both. Egress through a firewall isn't supported yet; the AKS subnet needs no default route or one to Internet."
      fi
    fi
  fi

  if [[ -z "${pg_json}" ]]; then
    check_fail "${vnet_name} has no subnet ${pg_subnet_id##*/} -- check network.postgres_subnet_id."
  else
    if azure_reserved_subnet "${pg_subnet_id##*/}"; then
      check_fail "${pg_subnet_id##*/} is a name Azure keeps for its own gateways and appliances; PostgreSQL can't go in it."
    fi
    delegations=$(jq -r '[.delegations[]?.serviceName] | join(", ")' <<<"${pg_json}")
    if [[ "${delegations}" == "Microsoft.DBforPostgreSQL/flexibleServers" ]]; then
      check_ok "${pg_subnet_id##*/} is delegated to PostgreSQL"
    elif [[ -z "${delegations}" ]]; then
      check_fail "${pg_subnet_id##*/} isn't delegated. PostgreSQL needs a subnet delegated to it, which then can't hold anything else: az network vnet subnet update --ids ${pg_subnet_id} --delegations Microsoft.DBforPostgreSQL/flexibleServers"
    else
      check_fail "${pg_subnet_id##*/} is delegated to ${delegations}. PostgreSQL needs its own subnet, delegated to Microsoft.DBforPostgreSQL/flexibleServers."
    fi
    prefix=$(jq -r '.addressPrefix // .addressPrefixes[0] // ""' <<<"${pg_json}")
    if [[ "${prefix}" =~ /([0-9]+)$ && ${BASH_REMATCH[1]} -gt 28 ]]; then
      check_fail "${pg_subnet_id##*/} is a /${BASH_REMATCH[1]}; the smallest subnet PostgreSQL takes is a /28."
    fi
  fi

  if [[ "$(azure_name_key "${vnet_rg}")" != "$(azure_name_key "${rg}")" ]]; then
    echo "  self-deploy.sh lets the deployer read and join ${vnet_name}, and give AKS Network Contributor on ${aks_subnet_id##*/} -- your account needs Owner or User Access Administrator on ${vnet_name}."
  fi
  rm -rf "${tmp:?}"
}

# network.postgres_private_dns_zone_id: the client's zone for the database's
# address. Azure writes the server's record into it, but doesn't link it to
# the VNet -- something in the VNet has to answer for it already: a link from
# the zone, or DNS servers that forward to Azure DNS where it's linked.
check_postgres_dns_zone() {
  local vnet_id="$1" dns="$2" zone_id zone_sub zone_rg zone tmp state links
  zone_id=$(cfg_get network.postgres_private_dns_zone_id)
  zone_sub=$(cut -d/ -f3 <<<"${zone_id}")
  zone_rg=$(cut -d/ -f5 <<<"${zone_id}")
  zone="${zone_id##*/}"
  tmp=$(mktemp -d)

  if ! az network private-dns zone show --ids "${zone_id}" -o none 2>"${tmp}/err"; then
    check_fail "can't read private DNS zone ${zone_id} -- check network.postgres_private_dns_zone_id, and that your account can see it ($(head -1 "${tmp}/err"))."
    rm -rf "${tmp:?}"
    return 0
  fi
  check_ok "PostgreSQL's address goes in your private DNS zone ${zone}"

  # Azure's own requirement for a zone in another subscription.
  if [[ "$(azure_name_key "${zone_sub}")" != "$(azure_name_key "$(cfg_get subscription_id)")" ]]; then
    state=$(az provider show --namespace Microsoft.DBforPostgreSQL --subscription "${zone_sub}" --query registrationState -o tsv 2>/dev/null || true)
    if [[ "${state}" != "Registered" ]]; then
      check_fail "${zone} is in subscription ${zone_sub}, where Microsoft.DBforPostgreSQL isn't registered${state:+ (${state})}. Azure needs it there too, or the server never finishes creating: az provider register --namespace Microsoft.DBforPostgreSQL --subscription ${zone_sub}"
    fi
  fi

  if [[ -n "${dns}" ]]; then
    check_warn "${vnet_id##*/} uses its own DNS servers (${dns}). The cluster can only find the PostgreSQL server if they resolve ${zone}: forward it, or *.postgres.database.azure.com, to Azure DNS (168.63.129.16) from a VNet ${zone} is linked to."
  elif ! links=$(az network private-dns link vnet list --subscription "${zone_sub}" --resource-group "${zone_rg}" \
    --zone-name "${zone}" --query "[].virtualNetwork.id" -o tsv 2>"${tmp}/err"); then
    check_warn "can't list ${zone}'s VNet links ($(head -1 "${tmp}/err")). ${vnet_id##*/} uses Azure DNS, so the cluster only finds the PostgreSQL server if ${zone} is linked to it."
  elif grep -Fxiq -- "${vnet_id}" <<<"${links}"; then
    check_ok "${zone} is linked to ${vnet_id##*/}"
  else
    check_fail "${zone} isn't linked to ${vnet_id##*/}, which uses Azure DNS, so the cluster couldn't find the PostgreSQL server. Link it: az network private-dns link vnet create --subscription ${zone_sub} --resource-group ${zone_rg} --zone-name ${zone} --name ${vnet_id##*/} --virtual-network ${vnet_id} --registration-enabled false"
  fi

  if [[ "$(azure_name_key "${zone_sub}/${zone_rg}")" != "$(azure_name_key "$(cfg_get subscription_id)/$(cfg_get resource_group_name)")" ]]; then
    echo "  self-deploy.sh gives the deployer Private DNS Zone Contributor on ${zone} -- your account needs Owner or User Access Administrator on it."
  fi
  rm -rf "${tmp:?}"
}

# Key Vault: the vault itself (control plane -- subscription Owner can read
# it), then the certificate (data plane -- needs a Key Vault data role, which
# Owner doesn't include, so not being able to read it is only a warning).
check_key_vault_certificate() {
  local kv_id cert_name vault tmp kv_json cert_json err my_tenant kv_tenant
  kv_id=$(cfg_get tls.key_vault_id)
  cert_name=$(cfg_get tls.key_vault_certificate_name)
  vault="${kv_id##*/}"

  command -v az >/dev/null 2>&1 || { check_fail "az is required to check a Key Vault certificate."; return 0; }
  tmp=$(mktemp -d)

  # az keyvault show takes a name and group, not --ids.
  if ! kv_json=$(az keyvault show --name "${vault}" --resource-group "$(cut -d/ -f5 <<<"${kv_id}")" \
    --subscription "$(cut -d/ -f3 <<<"${kv_id}")" -o json 2>"${tmp}/err"); then
    check_fail "can't read Key Vault ${kv_id} -- check tls.key_vault_id, and that your account can see that vault ($(head -1 "${tmp}/err"))."
    rm -rf "${tmp:?}"
    return 0
  fi

  if [[ "$(jq -r '.properties.enableRbacAuthorization // false' <<<"${kv_json}")" != "true" ]]; then
    check_fail "${vault} uses access policies, not Azure RBAC. ESO gets read access through an Azure role assignment, which an access-policy vault ignores. Switch the vault to Azure RBAC (its access policies stop applying), or export the certificate and use tls.source = \"file\"."
  fi
  my_tenant=$(az account show --subscription "$(cfg_get subscription_id)" --query tenantId -o tsv)
  kv_tenant=$(jq -r '.properties.tenantId' <<<"${kv_json}")
  if [[ "${kv_tenant}" != "${my_tenant}" ]]; then
    check_fail "${vault} is in another Entra tenant (${kv_tenant}). ESO's managed identity can only read vaults in this subscription's tenant (${my_tenant})."
  fi
  # The cluster reaches the vault like any client: over the public endpoint
  # unless the vault has a private endpoint in a network the cluster can
  # route to (with the vault's private DNS zone linked). Neither is
  # something Terraform sets up for a vault it doesn't own, so warn rather
  # than fail -- the client may well have that network in place.
  if [[ "$(jq -r '.properties.publicNetworkAccess // "Enabled"' <<<"${kv_json}")" == "Disabled" ]]; then
    check_warn "${vault} has public network access disabled, so the cluster can only reach it through a private endpoint in a network the cluster is connected to, with the vault's private DNS zone linked. Without that, the certificate never syncs into the cluster."
  elif [[ "$(jq -r '.properties.networkAcls.defaultAction // "Allow"' <<<"${kv_json}")" == "Deny" ]]; then
    check_warn "${vault}'s firewall is on. The cluster reads the certificate over the vault's public endpoint, so the firewall has to allow the cluster's outbound IP (self-deploy.sh shows how to find it if the certificate doesn't sync)."
  fi

  if cert_json=$(az keyvault certificate show --vault-name "${vault}" --name "${cert_name}" -o json 2>"${tmp}/err"); then
    if [[ "$(jq -r '.attributes.enabled' <<<"${cert_json}")" != "true" ]]; then
      check_fail "certificate ${cert_name} is disabled in ${vault}."
    fi
    if [[ "$(jq -r '.policy.keyProperties.exportable' <<<"${cert_json}")" != "true" ]]; then
      check_fail "certificate ${cert_name}'s private key isn't exportable, so nothing outside the vault can read it -- and nginx needs it. Import or create the certificate again with an exportable key."
    fi
    # .cer is null until a version has been issued (a pending request).
    if [[ -z "$(jq -r '.cer // empty' <<<"${cert_json}")" ]]; then
      check_fail "certificate ${cert_name} in ${vault} has no issued version yet -- finish its pending request first."
    elif ! { jq -r '.cer' <<<"${cert_json}" | openssl base64 -d -A >"${tmp}/cert.der" &&
      openssl x509 -inform DER -in "${tmp}/cert.der" -out "${tmp}/cert.pem" 2>/dev/null; }; then
      check_fail "couldn't read certificate ${cert_name} from ${vault} as an X.509 certificate."
    else
      tls_check_cert "${tmp}/cert.pem" "${DNS_ZONE}" "${HOSTS[@]}"
    fi
  else
    err=$(cat "${tmp}/err")
    if grep -q 'CertificateNotFound' <<<"${err}"; then
      check_fail "certificate ${cert_name} not found in ${vault} -- check tls.key_vault_certificate_name."
    elif grep -q 'ForbiddenByRbac' <<<"${err}"; then
      check_warn "your account can't read certificates in ${vault} (that needs a Key Vault data role such as Key Vault Certificate User -- Owner doesn't include one). Skipping the certificate checks; self-deploy.sh checks the certificate after ESO syncs it."
    elif grep -qE 'ForbiddenByFirewall|ForbiddenByConnection|not authorized' <<<"${err}"; then
      check_warn "${vault}'s firewall blocks this machine. Skipping the certificate checks; self-deploy.sh checks the certificate after ESO syncs it."
    else
      check_warn "couldn't read certificate ${cert_name} ($(head -1 <<<"${err}")). Skipping the certificate checks; self-deploy.sh checks it after ESO syncs it."
    fi
  fi
  rm -rf "${tmp:?}"
}

if command -v az >/dev/null 2>&1 && az account show --subscription "$(cfg_get subscription_id)" >/dev/null 2>&1; then
  check_names
  check_resource_group
  if [[ -n "$(cfg_get network.vnet_id)" ]]; then
    check_network
  fi
else
  check_warn "az isn't logged in to subscription $(cfg_get subscription_id) -- skipping the checks that need Azure."
fi
if [[ -z "$(cfg_get network.vnet_id)" ]]; then
  check_ranges "the VNet created from vnet_cidr" "$(cfg_get vnet_cidr)"
fi

case "${TLS_SOURCE}" in
  letsencrypt)
    echo "  ✓ TLS: Let's Encrypt issues and renews the certificate for *.${DNS_ZONE}"
    ;;
  file)
    CERT_FILE=$(cfg_path tls.cert_file)
    KEY_FILE=$(cfg_path tls.key_file)
    echo "  TLS: your certificate files ${CERT_FILE} and ${KEY_FILE}"
    if [[ ! -r "${CERT_FILE}" || ! -r "${KEY_FILE}" ]]; then
      check_fail "can't read $([[ -r "${CERT_FILE}" ]] || echo "${CERT_FILE} ")$([[ -r "${KEY_FILE}" ]] || echo "${KEY_FILE}") -- check tls.cert_file and tls.key_file (relative paths are relative to ${REPO_ROOT})."
    else
      tls_check_pem "${CERT_FILE}" "${KEY_FILE}" "${DNS_ZONE}" "${HOSTS[@]}"
    fi
    ;;
  key_vault)
    echo "  TLS: your certificate $(cfg_get tls.key_vault_certificate_name) in Key Vault $(cfg_get tls.key_vault_id | sed 's|.*/||')"
    check_key_vault_certificate
    ;;
esac

if [[ ${CHECK_FAILURES} -gt 0 ]]; then
  echo "✗ Preflight failed -- fix the ✗ above and run again. Nothing was created."
  exit 1
fi
echo "✓ Preflight passed."
