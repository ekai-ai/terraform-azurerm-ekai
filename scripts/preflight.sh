#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# preflight.sh  —  read-only checks before self-deploy.sh creates anything
#
# Usage:  ./scripts/preflight.sh <ENV>
#
# Changes nothing. Checks the settings, the globally unique names, the
# resource group, the availability zones, the network and a certificate you
# bring, printing ✓ / ⚠ / ✗ per check; exits 1 if anything is ✗.
# self-deploy.sh runs this first.
#
# With PREFLIGHT_FIX_FILE set (by self-deploy.sh), a zone setting that would
# fail a new install is also written there as the {zones, enable_ha} that
# would work, for self-deploy.sh to offer.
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
# shellcheck source=lib/zones.sh
source "${SCRIPT_DIR}/lib/zones.sh"
# shellcheck source=lib/quota.sh
source "${SCRIPT_DIR}/lib/quota.sh"
# shellcheck source=lib/policy.sh
source "${SCRIPT_DIR}/lib/policy.sh"

PREFLIGHT_TMP=$(mktemp -d)
trap 'rm -rf "${PREFLIGHT_TMP:?}"' EXIT

echo "==> Preflight checks for ${ENV}"
cfg_load "${ENV}"
check_ok "settings in ${CFG_FILE} are valid"

DNS_ZONE=$(cfg_get dns_zone)
TLS_SOURCE=$(cfg_get tls.source)
HOSTS=("portal.${DNS_ZONE}" "backend.${DNS_ZONE}" "erd.${DNS_ZONE}" "$(cfg_get argocd_ingress_host)")

# self-deploy.sh does its Azure changes as you: a service principal login is
# usually the last run's deployer, which can't create another. MFA is read
# from the token's amr claim, when it's there.
check_login() {
  local sub account type name amr
  sub=$(cfg_get subscription_id)
  account=$(az account show --subscription "${sub}" --query user -o json 2>/dev/null) || account='{}'
  type=$(jq -r '.type // ""' <<<"${account}")
  name=$(jq -r '.name // ""' <<<"${account}")
  if [[ "${type}" == "servicePrincipal" ]]; then
    check_fail "az is signed in as a service principal or managed identity (${name}), most likely an earlier run's deployer. self-deploy.sh needs your own account: run az login, then run this again."
    return 0
  fi
  amr=$(token_claims "${sub}" | jq -r 'if (.amr | type) == "array" then .amr | join(" ") else empty end' 2>/dev/null || true)
  if [[ -z "${amr}" ]]; then
    check_ok "signed in to Azure as ${name}"
  elif grep -qw mfa <<<"${amr}"; then
    check_ok "signed in to Azure as ${name}, with MFA"
  else
    check_warn "signed in to Azure as ${name} without MFA (${amr}). Azure is making MFA mandatory for changes made through the CLI, so self-deploy.sh's may be refused: run az login again and complete MFA."
  fi
}

# A name that's already this env's (a re-run) is fine.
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

check_resource_group() {
  local sub rg env mode others count names managed
  sub=$(cfg_get subscription_id)
  rg=$(cfg_get resource_group_name)
  env=$(cfg_get env_name)
  if ! mode=$(resource_group_mode "${sub}" "${rg}" "${env}"); then
    check_warn "couldn't look at resource group ${rg}; skipping its checks."
    return 0
  fi
  RG_MODE="${mode}"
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
      # The custom role is only there if an earlier run had the setting.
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

# cluster_state: sets CLUSTER_STATE to exists, new (no cluster yet) or
# unknown (az's error in CLUSTER_ERR). Asks Azure once.
CLUSTER_STATE=""
CLUSTER_ERR=""
cluster_state() {
  [[ -n "${CLUSTER_STATE}" ]] && return 0
  if CLUSTER_ERR=$(az aks show --resource-group "$(cfg_get resource_group_name)" --name "$(cfg_get cluster_name)" \
    --subscription "$(cfg_get subscription_id)" -o none 2>&1); then
    CLUSTER_STATE=exists
  elif grep -qE 'ResourceNotFound|ResourceGroupNotFound' <<<"${CLUSTER_ERR}"; then
    CLUSTER_STATE=new
  else
    CLUSTER_STATE=unknown
  fi
}

# PostgreSQL server names are global, and a destroyed server keeps its name
# while Azure drops it (ServerDropping) -- a quick redeploy of the same env
# then fails at the PostgreSQL step.
check_postgres_name() {
  local sub rg region name available state
  sub=$(cfg_get subscription_id)
  rg=$(cfg_get resource_group_name)
  region=$(azure_name_key "$(cfg_get region)")
  name="ekai-$(cfg_get env_name)-db-$(cfg_get region)"
  if state=$(az postgres flexible-server show --name "${name}" --resource-group "${rg}" --subscription "${sub}" --query state -o tsv 2>/dev/null); then
    check_ok "PostgreSQL server ${name} already exists in ${rg} (a re-run, state ${state})"
    return 0
  fi
  available=$(az rest --method post --only-show-errors \
    --uri "https://management.azure.com/subscriptions/${sub}/providers/Microsoft.DBforPostgreSQL/locations/${region}/checkNameAvailability?api-version=2024-08-01" \
    --body "{\"name\": \"${name}\", \"type\": \"Microsoft.DBforPostgreSQL/flexibleServers\"}" --query nameAvailable -o tsv 2>/dev/null || true)
  case "${available}" in
    true) check_ok "PostgreSQL server name ${name} is free" ;;
    false) check_fail "PostgreSQL server name ${name} is taken. If this env was destroyed in the last hour or so, Azure is still dropping the old server -- wait and run again; otherwise pick a different env_name (server names are global)." ;;
    *) check_warn "couldn't check whether PostgreSQL server name ${name} is free (Microsoft.DBforPostgreSQL may not be registered in this subscription yet)." ;;
  esac
}

# vm_skus_file: prints the file with the region's VM SKUs (lib/zones.sh),
# fetched once; returns 1, with az's error in ${PREFLIGHT_TMP}/vm-skus.err,
# if it can't be.
vm_skus_file() {
  local f="${PREFLIGHT_TMP}/vm-skus.json"
  if [[ ! -e "${f}.done" ]]; then
    echo "  … reading the VM sizes available in $(cfg_get region) (Azure can take a minute)" >&2
    zones_vm_skus "$(cfg_get subscription_id)" "$(azure_name_key "$(cfg_get region)")" >"${f}" 2>"${PREFLIGHT_TMP}/vm-skus.err" || : >"${f}"
    : >"${f}.done"
  fi
  [[ -s "${f}" ]] || return 1
  echo "${f}"
}

# The zones, VM sizes and PostgreSQL SKU against what this subscription can
# use in the region (lib/zones.sh). A subscription limited to some of a
# region's zones otherwise fails the apply part-way through.
check_zones() {
  local sub region tmp vm_skus pg_file cfg plan zones problems=() problem fix what suggest size_fix other_family setting size state
  sub=$(cfg_get subscription_id)
  region=$(azure_name_key "$(cfg_get region)")
  zones=$(cfg_get zones)
  tmp=$(mktemp -d)

  if ! vm_skus=$(vm_skus_file); then
    check_warn "couldn't list the VM sizes this subscription can use in ${region} ($(grep -m1 . "${PREFLIGHT_TMP}/vm-skus.err" || echo "timed out")); skipping the zone checks."
    rm -rf "${tmp:?}"
    return 0
  fi
  pg_file="${tmp}/pg.json"
  if ! zones_pg_skus "${sub}" "${region}" >"${pg_file}" 2>"${tmp}/err"; then
    check_warn "couldn't list PostgreSQL's SKUs in ${region} ($(grep -m1 . "${tmp}/err" || echo "timed out")); its zones weren't checked."
    pg_file=""
  elif [[ "$(jq -r '.[0].restricted // empty' "${pg_file}")" == "Enabled" ]]; then
    check_fail "PostgreSQL Flexible Server is restricted for this subscription in ${region}. Pick another region, or ask Azure support to enable it (quota request: PostgreSQL Flexible Server, region access)."
  fi
  cfg=$(jq -c '{zones, vm_size, app_vm_size, postgres_sku: .postgres_flexible_server_sku_name, enable_ha}' <<<"${CFG_JSON}")
  if ! plan=$(zones_plan "${vm_skus}" "${pg_file}" "${region}" "${cfg}"); then
    check_warn "couldn't read Azure's SKU lists for ${region}; skipping the zone checks."
    rm -rf "${tmp:?}"
    return 0
  fi
  rm -rf "${tmp:?}"

  # A size this subscription can't use: suggest ones it can, and on a new
  # install hand the first to self-deploy.sh to offer (vm_size's family is
  # put last for app_vm_size, so the two pools don't share one quota).
  size_fix="{}"
  other_family=""
  while IFS=$'\t' read -r setting size state; do
    case "${state}" in
      missing | location)
        suggest=$(zones_suggest_sizes "${vm_skus}" "${size}" "${other_family}")
        if [[ "${state}" == "missing" ]]; then
          check_fail "${setting} ${size} isn't offered in ${region}. Set ${setting} to a size that is."
        else
          check_fail "${setting} ${size} isn't available to this subscription in ${region} (NotAvailableForSubscription). Set ${setting} to another size${suggest:+ -- this subscription can use $(paste -sd, <<<"${suggest}" | sed 's/,/, /g')}, or ask Azure support to enable it."
        fi
        if [[ -n "${suggest}" ]]; then
          size_fix=$(jq -c --arg k "${setting}" --arg v "$(head -1 <<<"${suggest}")" '. + {($k): $v}' <<<"${size_fix}")
          [[ "${setting}" == "vm_size" ]] && other_family=$(zones_size_family "${vm_skus}" "$(head -1 <<<"${suggest}")")
        fi
        ;;
      *) [[ "${setting}" == "vm_size" ]] && other_family=$(zones_size_family "${vm_skus}" "${size}") ;;
    esac
  done < <(jq -r '.vm[] | [.setting, .size, .state] | @tsv' <<<"${plan}")
  if [[ "${size_fix}" != "{}" ]]; then
    cluster_state
    if [[ "${CLUSTER_STATE}" == "new" && "${CFG_FILE}" == *.json && -n "${PREFLIGHT_FIX_FILE:-}" ]]; then
      zones_add_fix "${PREFLIGHT_FIX_FILE}" "${size_fix}"
      echo "    These work here: $(zones_fix_what "${size_fix}")."
    fi
  fi
  case "$(jq -r '.pg.state' <<<"${plan}")" in
    missing) check_fail "postgres_flexible_server_sku_name $(cfg_get postgres_flexible_server_sku_name) isn't offered in ${region}. Set it to a SKU that is (az postgres flexible-server list-skus --location ${region})." ;;
    unknown) [[ -n "${pg_file}" ]] && check_warn "couldn't find postgres_flexible_server_sku_name $(cfg_get postgres_flexible_server_sku_name) in PostgreSQL's SKU list; its zones weren't checked." ;;
  esac

  while IFS= read -r problem; do
    [[ -n "${problem}" ]] && problems+=("${problem}")
  done < <(jq -r --arg region "${region}" --arg sku "$(cfg_get postgres_flexible_server_sku_name)" '
    def list: if . == [] then "none" else join(", ") end;
    (.bad[] as $b | .vm[] | select(.setting == $b.setting)
      | "\(.setting) \(.size) can'\''t use zone(s) \($b.zones | join(", ")) in \($region) on this subscription (it can use: \(.zones | list))"),
    (select(.primary_ok | not) | "PostgreSQL \($sku) can'\''t go in zone \(.primary), the first of zones (it can use: \(.pg.zones | list))"),
    (select(.ha_ok | not) | if .pg.zone_redundant | not
      then "enable_ha = true needs zone-redundant HA, which PostgreSQL \($sku) doesn'\''t offer in \($region)"
      else "enable_ha = true puts the standby in zone \(.standby), which PostgreSQL \($sku) can'\''t use (it can use: \(.pg.zones | list))" end)
  ' <<<"${plan}")

  if [[ ${#problems[@]} -eq 0 ]]; then
    if [[ "${zones}" == "[]" ]]; then
      check_ok "zones = []: the node pools aren't pinned to zones"
    elif [[ "$(jq '[.vm[] | select(.state == "ok")] | length' <<<"${plan}")" == "2" ]]; then
      check_ok "vm_size and app_vm_size can use zones = ${zones} in ${region} on this subscription"
    fi
    return 0
  fi

  cluster_state
  if [[ "${CLUSTER_STATE}" == "exists" ]]; then
    for problem in "${problems[@]}"; do
      check_warn "${problem}."
    done
    check_warn "the cluster already exists, so preflight doesn't change zones for you: existing node pools and the database stay where they are, but changing zones replaces every AKS node pool (all nodes are recreated). Until then, scaling out into a zone the subscription can't use fails -- ask Azure support to enable the zone, or plan that replacement."
    return 0
  fi
  for problem in "${problems[@]}"; do
    check_fail "${problem}."
  done

  fix=$(jq -c --argjson cfg "${cfg}" '.fix | if . == null then null else {zones, enable_ha: (if $cfg.enable_ha and (.enable_ha | not) then false else null end)} end' <<<"${plan}")
  if [[ "${fix}" == "null" ]]; then
    echo "    No zone works for both vm_size and app_vm_size (and PostgreSQL) here: pick other sizes or another region."
    return 0
  fi
  what="zones = $(jq -c '.zones' <<<"${fix}")"
  [[ "$(jq -r '.enable_ha' <<<"${fix}")" == "false" ]] && what+=" and enable_ha = false"
  if [[ "${CLUSTER_STATE}" == "new" && "${CFG_FILE}" == *.json && -n "${PREFLIGHT_FIX_FILE:-}" ]]; then
    zones_add_fix "${PREFLIGHT_FIX_FILE}" "$(jq -c '{zones} + (if .enable_ha == false then {enable_ha: false} else {} end)' <<<"${fix}")"
    echo "    These work here: ${what}."
  else
    echo "    Set ${what} in ${CFG_FILE}$([[ "${CLUSTER_STATE}" == "new" && "${CFG_FILE}" == *.json ]] && echo " (self-deploy.sh offers to)")."
  fi
}

# The resource group's mode (lib/azure.sh), once check_resource_group has
# looked; "" if it couldn't.
RG_MODE=""

# Whether you can make self-deploy.sh's changes: create resources and assign
# roles, on the subscription or at least the resource group. Azure's
# permissions API answers for every role you hold, custom ones and through
# groups included. Sets CAN_REGISTER (yes, no, unknown): registering resource
# providers needs the subscription.
CAN_REGISTER=unknown
check_roles() {
  local sub rg sub_perms rg_perms held sub_write=no sub_grant=no rg_write=no rg_grant=no caller oid _type
  sub=$(cfg_get subscription_id)
  rg=$(cfg_get resource_group_name)
  if ! sub_perms=$(permissions "/subscriptions/${sub}" 2>/dev/null); then
    check_warn "couldn't read your permissions on subscription ${sub}, so your roles weren't checked."
    return 0
  fi
  perms_allow "Microsoft.Resources/subscriptions/resourceGroups/write" <<<"${sub_perms}" && sub_write=yes
  perms_allow "Microsoft.Authorization/roleAssignments/write" <<<"${sub_perms}" && sub_grant=yes
  CAN_REGISTER=no
  perms_allow "Microsoft.ContainerService/register/action" <<<"${sub_perms}" && CAN_REGISTER=yes
  if [[ -n "${RG_MODE}" && "${RG_MODE}" != "new" ]] && rg_perms=$(permissions "/subscriptions/${sub}/resourceGroups/${rg}" 2>/dev/null); then
    perms_allow "Microsoft.ContainerService/managedClusters/write" <<<"${rg_perms}" && rg_write=yes
    perms_allow "Microsoft.Authorization/roleAssignments/write" <<<"${rg_perms}" && rg_grant=yes
  fi

  if [[ "${sub_write}" == "yes" && "${sub_grant}" == "yes" ]]; then
    check_ok "you can create resources and assign roles on subscription ${sub}"
    return 0
  fi
  # Only to say what you have: listing assignments is slow.
  held="couldn't list them"
  caller=$(caller_principal)
  if [[ -n "${caller}" ]]; then
    IFS=$'\t' read -r oid _type <<<"${caller}"
    held=$(az role assignment list --assignee-object-id "${oid}" --all --include-inherited --include-groups \
      --fill-principal-name false --subscription "${sub}" -o json 2>/dev/null | role_names "${sub}" "${rg}") || held="couldn't list them"
  fi
  if [[ "${rg_write}" == "yes" && "${rg_grant}" == "yes" ]]; then
    check_warn "you can create resources and assign roles in ${rg}, but not on the whole subscription (your roles: ${held}). That's enough only if the resource providers are registered (checked below)$(cfg_bool purge_vault_on_destroy && echo ", and purge_vault_on_destroy = true needs a role on the subscription"). Otherwise ask an Owner for Owner (or Contributor + User Access Administrator) on subscription ${sub}."
  elif [[ "${RG_MODE}" == "new" ]]; then
    check_fail "self-deploy.sh creates resource group ${rg}, registers resource providers and assigns roles, which needs Owner (or Contributor + User Access Administrator) on subscription ${sub} (your roles: ${held}). Ask an Owner to grant it -- or to create ${rg} and give you Owner on it, if the resource providers are already registered."
  else
    check_fail "self-deploy.sh creates resources and assigns roles, which needs Owner (or Contributor + User Access Administrator) on subscription ${sub} or on ${rg} (your roles: ${held}). Ask an Owner to grant it."
  fi
}

# self-deploy.sh registers the deployer's app (az ad sp create-for-rbac), or
# resets the secret of the one an earlier run registered. Tenants can turn off
# registering apps for users; these Entra roles can still do it (role
# template IDs).
APP_ADMIN_ROLE_IDS='["62e90394-69f5-4237-9190-012177145e10", "9b895d92-2cd3-44c7-9d02-a6ac2d5ea5c3", "158c047a-c907-4556-b7ef-446551a6b5f7"]'
APP_DEVELOPER_ROLE_ID="cf1c38e5-3621-4004-a7cb-879624dced7c"
check_app_registration() {
  local sp_name caller oid _type roles admin developer app_id owners allowed
  sp_name="ekai-terraform-${ENV}"
  caller=$(caller_principal)
  if [[ -z "${caller}" ]]; then
    check_warn "couldn't resolve your az login's object ID, so whether you can register the deployer's app wasn't checked."
    return 0
  fi
  IFS=$'\t' read -r oid _type <<<"${caller}"
  # Active Entra roles only: one you'd have to activate in PIM isn't listed.
  roles=$(az rest --method get --only-show-errors \
    --url "https://graph.microsoft.com/v1.0/me/transitiveMemberOf/microsoft.graph.directoryRole?\$select=displayName,roleTemplateId" \
    --query value -o json 2>/dev/null) || roles='[]'
  admin=$(jq -r --argjson ids "${APP_ADMIN_ROLE_IDS}" '[.[] | select(.roleTemplateId as $t | $ids | index($t)) | .displayName] | first // empty' <<<"${roles}")
  developer=$(jq -r --arg id "${APP_DEVELOPER_ROLE_ID}" '[.[] | select(.roleTemplateId == $id) | .displayName] | first // empty' <<<"${roles}")

  # --display-name matches by prefix, so the exact name is picked out.
  if ! app_id=$(az ad sp list --display-name "${sp_name}" --query "[?displayName=='${sp_name}'] | [0].appId" -o tsv 2>/dev/null); then
    check_warn "couldn't look up service principal ${sp_name} in Entra, so whether you can register the deployer's app wasn't checked."
    return 0
  fi
  if [[ -n "${app_id}" ]]; then
    if [[ -n "${admin}" ]]; then
      check_ok "service principal ${sp_name} exists (an earlier run); as ${admin} you can reset its secret"
    elif ! owners=$(az ad app owner list --id "${app_id}" --query "[].id" -o tsv 2>/dev/null); then
      check_warn "service principal ${sp_name} exists (an earlier run) and self-deploy.sh resets its secret; couldn't read its app's owners to check you can."
    elif grep -Fxq "${oid}" <<<"${owners}"; then
      check_ok "service principal ${sp_name} exists (an earlier run) and you own its app, so self-deploy.sh can reset its secret"
    else
      check_fail "service principal ${sp_name} exists (an earlier run) and self-deploy.sh resets its secret, which needs you to own its app or hold Application Administrator. Ask an owner of the app to run: az ad app owner add --id ${app_id} --owner-object-id ${oid}"
    fi
    return 0
  fi

  allowed=$(az rest --method get --only-show-errors --url "https://graph.microsoft.com/v1.0/policies/authorizationPolicy" \
    --query defaultUserRolePermissions.allowedToCreateApps -o tsv 2>/dev/null || true)
  if [[ "${allowed}" == "true" ]]; then
    check_ok "you can register the deployer's app (${sp_name}): this tenant lets users register applications"
  elif [[ -n "${admin}${developer}" ]]; then
    check_ok "you can register the deployer's app (${sp_name}) as ${admin:-${developer}}"
  elif [[ "${allowed}" == "false" ]]; then
    check_fail "self-deploy.sh registers an app for the deployer (${sp_name}), but this tenant doesn't let users register applications and you have no Entra role that can. Ask a Global Administrator for Application Developer, then run this again."
  else
    check_warn "couldn't read whether this tenant lets users register applications; self-deploy.sh registers one for the deployer (${sp_name}). If it can't, you need Application Developer in Entra."
  fi
}

# self-deploy.sh registers the resource providers that aren't yet, which
# needs a role on the subscription (check_roles sets CAN_REGISTER).
check_providers() {
  local sub states missing
  sub=$(cfg_get subscription_id)
  if ! states=$(az provider list --subscription "${sub}" --query "[].{namespace: namespace, state: registrationState}" -o json 2>/dev/null); then
    check_warn "couldn't list the subscription's resource providers; self-deploy.sh registers the ones it needs."
    return 0
  fi
  # az lists some namespaces in lowercase (microsoft.insights).
  missing=$(jq -r '[.[] | {key: (.namespace | ascii_downcase), value: .state}] | from_entries as $s
    | $ARGS.positional[] | . as $n | ($s[$n | ascii_downcase] // "NotRegistered") as $state
    | select($state != "Registered") | "\($n) (\($state))"' --args "${REQUIRED_PROVIDERS[@]}" <<<"${states}" | paste -sd, - | sed 's/,/, /g')
  if [[ -z "${missing}" ]]; then
    check_ok "the resource providers Ekai needs are registered"
  elif [[ "${CAN_REGISTER}" == "no" ]]; then
    check_fail "these resource providers aren't registered and you can't register them: ${missing}. Ask an Owner or Contributor of subscription ${sub} to run, for each: az provider register --subscription ${sub} --namespace <name>"
  else
    check_warn "these resource providers aren't registered yet: ${missing}. self-deploy.sh registers them."
  fi
}

# vCPU quota (lib/quota.sh). On a new install the pools' minimum has to fit
# in what's free; their peak (the autoscalers' maximum plus upgrade surge)
# not fitting is a warning. Once the cluster exists its own nodes are in the
# usage, so only the peak against the limit is looked at.
check_quota() {
  local sub region vm_skus cfg rows usage row name limit used free start peak
  sub=$(cfg_get subscription_id)
  region=$(azure_name_key "$(cfg_get region)")
  if ! vm_skus=$(vm_skus_file); then
    check_warn "couldn't list the VM sizes in ${region}, so the vCPU quota wasn't checked."
    return 0
  fi
  usage="${PREFLIGHT_TMP}/usage.json"
  if ! az vm list-usage --location "${region}" --subscription "${sub}" -o json >"${usage}" 2>/dev/null; then
    check_warn "couldn't read the vCPU quota in ${region} (az vm list-usage); it wasn't checked."
    return 0
  fi
  cfg=$(jq -c '{vm_size, app_vm_size, system_min: .system_node_pool_min_count, system_max: .system_node_pool_max_count,
    app_min: .app_node_pool_min_count, app_max: .app_node_pool_max_count}' <<<"${CFG_JSON}")
  if ! rows=$(quota_plan "${vm_skus}" "${usage}" "${cfg}" | jq -c '.[]'); then
    check_warn "couldn't read the vCPU quota in ${region}; it wasn't checked."
    return 0
  fi
  cluster_state
  while IFS= read -r row; do
    [[ -n "${row}" ]] || continue
    IFS=$'\t' read -r name limit used free start peak < <(jq -r '[.name, .limit, .used, .free, .start, .peak] | @tsv' <<<"${row}")
    if [[ "${CLUSTER_STATE}" == "exists" ]]; then
      if [[ ${limit} -lt ${peak} ]]; then
        check_warn "${name} quota in ${region} is ${limit}, but the node pools at their maximum plus upgrade surge need ${peak}. Request an increase (Azure portal: Quotas > Compute) or lower the node pool maximums."
      else
        check_ok "${name} quota in ${region}: ${limit}, enough for the node pools' peak (${peak})"
      fi
    elif [[ ${free} -lt ${start} ]]; then
      check_fail "${name} quota in ${region}: ${free} free of ${limit} (${used} in use), but the node pools need ${start} to start. Request an increase (Azure portal: Quotas > Compute), pick another vm_size/app_vm_size, or lower the node pool minimums."
    elif [[ ${free} -lt ${peak} ]]; then
      check_warn "${name} quota in ${region}: ${free} free of ${limit}, enough to start (${start}) but not for the autoscalers' maximum plus upgrade surge (${peak}): scaling out or upgrading can stall. Request an increase (Azure portal: Quotas > Compute) or lower the node pool maximums."
    else
      check_ok "${name} quota in ${region}: ${free} free, enough for the node pools' peak (${peak})"
    fi
  done <<<"${rows}"
}

# Azure Policy assignments that may deny what the deploy creates
# (lib/policy.sh). Only a warning: their other conditions aren't evaluated.
check_policy() {
  local sub rg dir id n rows count
  sub=$(cfg_get subscription_id)
  rg=$(cfg_get resource_group_name)
  dir="${PREFLIGHT_TMP}/policy"
  mkdir -p "${dir}"
  if ! az policy assignment list --disable-scope-strict-match --subscription "${sub}" -o json >"${dir}/all.json" 2>/dev/null ||
    ! policy_applicable "${dir}/all.json" "${sub}" "${rg}" >"${dir}/assignments.json"; then
    check_warn "couldn't list the Azure Policy assignments on subscription ${sub}; a policy that denies what Ekai creates would only show in the apply."
    return 0
  fi
  if [[ "$(jq 'length' "${dir}/assignments.json")" == "0" ]]; then
    check_ok "no enforced Azure Policy assignment covers ${rg}"
    return 0
  fi
  # Initiatives, then every definition they or the assignments use: the list
  # has the built-in and this subscription's own, the rest are read one by one.
  : >"${dir}/sets.jsonl"
  while IFS= read -r id; do
    az rest --method get --only-show-errors --url "https://management.azure.com${id}?api-version=2023-04-01" -o json >>"${dir}/sets.jsonl" 2>/dev/null || true
  done < <(jq -r '.[].policyDefinitionId | select(test("/policySetDefinitions/"; "i"))' "${dir}/assignments.json" | sort -u)
  jq -s '.' "${dir}/sets.jsonl" >"${dir}/sets.json"
  if ! az policy definition list --subscription "${sub}" -o json >"${dir}/defs.json" 2>/dev/null; then
    check_warn "couldn't read the Azure Policy definitions; whether a policy denies what Ekai creates wasn't checked."
    return 0
  fi
  : >"${dir}/more.jsonl"
  n=0
  while IFS= read -r id; do
    n=$((n + 1))
    [[ ${n} -le 30 ]] || break
    az rest --method get --only-show-errors --url "https://management.azure.com${id}?api-version=2023-04-01" -o json >>"${dir}/more.jsonl" 2>/dev/null || true
  done < <(jq -r --slurpfile defs "${dir}/defs.json" '
      ([$defs[0][].id | ascii_downcase] | map({key: ., value: true}) | from_entries) as $known
      | [(.[].policyDefinitionId // empty | select(test("/policyDefinitions/"; "i"))), (.[].properties.policyDefinitions[]?.policyDefinitionId)]
      | unique[] | select($known[ascii_downcase] | not)' \
    <(jq -s '.[0] + .[1]' "${dir}/assignments.json" "${dir}/sets.json"))
  jq -s '.[0] + .[1:]' "${dir}/defs.json" "${dir}/more.jsonl" >"${dir}/all-defs.json"

  if ! rows=$(policy_denies "${dir}/assignments.json" "${dir}/all-defs.json" "${dir}/sets.json"); then
    check_warn "couldn't evaluate the Azure Policy assignments on ${rg}; skipping that check."
    return 0
  fi
  count=$(jq 'length' <<<"${rows}")
  if [[ "${count}" == "0" ]]; then
    check_ok "no enforced Azure Policy assignment denies the resource types Ekai creates"
    return 0
  fi
  while IFS= read -r row; do
    check_warn "${row}"
  done < <(jq -r '.[:8][] | "Azure Policy \"\(.assignment)\" denies with \"\(.definition)\" (\(if .types == "any" then "any resource type" else .types | join(", ") end)), assigned at \(.scope). If its conditions match what Ekai creates, the apply fails part-way -- check them, or ask your Azure admins for an exemption on \($rg)."' --arg rg "${rg}" <<<"${rows}")
  [[ ${count} -gt 8 ]] && check_warn "... and $((count - 8)) more Azure Policy deny rules like these."
  return 0
}

# Classic Azure CNI gives pods VNet addresses, so pod_cidr only counts with overlay.
cluster_range_settings() {
  echo "network.service_cidr"
  if [[ "$(cfg_get network.plugin_mode)" == "overlay" ]]; then
    echo "network.pod_cidr"
  fi
}

# check_ranges <VNet description> <VNet range>...: the same check modules/aks
# makes at plan time, run before anything is created.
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
# network can answer.
check_network() {
  local sub rg region vnet_id aks_subnet_id pg_subnet_id vnet_rg vnet_name tmp
  local vnet_json usage_json aks_json pg_json location dns peered key range other
  local delegations nsg route_table default_hop prefix sys app max_nodes needed free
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

  if network_creates_subnets; then
    check_new_subnets "${vnet_json}"
    if [[ "$(azure_name_key "${vnet_rg}")" != "$(azure_name_key "${rg}")" ]]; then
      echo "  self-deploy.sh lets the deployer read and join ${vnet_name}, create and delete subnets in it, and give AKS Network Contributor on its own -- your account needs Owner or User Access Administrator on ${vnet_name}."
    fi
    rm -rf "${tmp:?}"
    return 0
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

    # First install only: on a re-run the nodes already hold their addresses.
    # Same count as modules/aks.
    cluster_state
    if [[ "${CLUSTER_STATE}" == "exists" ]]; then
      check_ok "the cluster already exists in ${aks_subnet_id##*/} (a re-run)"
    elif [[ "${CLUSTER_STATE}" == "new" ]]; then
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
      check_warn "couldn't tell whether the cluster exists yet ($(head -1 <<<"${CLUSTER_ERR}")), so the free addresses in ${aks_subnet_id##*/} weren't checked."
    fi

    # AKS leaves a subnet's network security group alone.
    nsg=$(jq -r '.networkSecurityGroup.id // empty' <<<"${aks_json}")
    if [[ -n "${nsg}" ]]; then
      check_warn "${aks_subnet_id##*/} has network security group ${nsg##*/}, which AKS doesn't change. It has to let your users reach the ingress load balancer on TCP 80 and 443 (its IP is known after the deploy), and keep traffic within the VNet allowed."
    fi

    # A default route to a firewall breaks the load balancer's outbound and
    # the ingress replies.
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

# network.aks_subnet_cidr/postgres_subnet_cidr: the two ranges Terraform
# creates subnets from have to be free ranges of the VNet. On a re-run the
# subnets already exist under the names modules/vnet gives them.
check_new_subnets() {
  local vnet_json="$1" vnet_name cluster key setting cidr name existing other space inside len sys app max_nodes needed usable sub_name sub_prefixes p
  vnet_name=$(jq -r '.name' <<<"${vnet_json}")
  cluster=$(cfg_get cluster_name)
  for key in aks postgres; do
    setting="network.${key}_subnet_cidr"
    cidr=$(cfg_get "${setting}")
    name="${cluster}-$([[ "${key}" == aks ]] && echo nodes || echo postgres)"
    existing=$(jq -r --arg n "${name}" '.subnets[]? | select(.name == $n) | (.addressPrefix // .addressPrefixes[0] // "")' <<<"${vnet_json}")
    if [[ -n "${existing}" ]]; then
      if [[ "${existing}" == "${cidr}" ]]; then
        check_ok "subnet ${name} (${cidr}) already exists in ${vnet_name} (a re-run)"
      else
        check_fail "${vnet_name} already has a subnet ${name} with ${existing}, but ${setting} is ${cidr}. Set ${setting} back to ${existing}: a subnet in use can't change its range."
      fi
      continue
    fi
    inside=0
    for space in $(jq -r '.addressSpace.addressPrefixes[]' <<<"${vnet_json}"); do
      if cidr_overlap "${cidr}" "${space}" && [[ ${cidr#*/} -ge ${space#*/} ]]; then
        inside=1
      fi
    done
    if [[ ${inside} -eq 0 ]]; then
      check_fail "${setting} ${cidr} isn't inside ${vnet_name}'s address space ($(jq -r '.addressSpace.addressPrefixes | join(", ")' <<<"${vnet_json}")). Pick a free range in it."
      continue
    fi
    other=$(jq -r '.subnets[]? | "\(.name) \(.addressPrefix // (.addressPrefixes // [] | join(" ")))"' <<<"${vnet_json}" | while read -r sub_name sub_prefixes; do
      for p in ${sub_prefixes}; do
        if cidr_overlap "${cidr}" "${p}"; then
          echo "${sub_name} (${p})"
        fi
      done
    done | paste -sd, - | sed 's/,/, /g')
    if [[ -n "${other}" ]]; then
      check_fail "${setting} ${cidr} overlaps ${vnet_name}'s subnet ${other}. Pick a range no subnet uses."
      continue
    fi
    check_ok "${setting} ${cidr} is free in ${vnet_name}; subnet ${name} will be created there"
  done

  # Same count as modules/aks, on the range instead of the free addresses.
  cidr=$(cfg_get network.aks_subnet_cidr)
  len=${cidr#*/}
  sys=$(cfg_get system_node_pool_max_count)
  app=$(cfg_get app_node_pool_max_count)
  max_nodes=$((sys + (sys * 6 + 9) / 10 + app + (app + 1) / 2))
  needed=${max_nodes}
  [[ "$(cfg_get network.plugin_mode)" == "overlay" ]] || needed=$((max_nodes * 31))
  usable=$(((1 << (32 - len)) - 5))
  if [[ ${usable} -lt ${needed} ]]; then
    if [[ "$(cfg_get network.plugin_mode)" == "overlay" ]]; then
      check_fail "network.aks_subnet_cidr ${cidr} has ${usable} usable addresses, but up to ${max_nodes} nodes (the autoscalers' maximum plus upgrade surge) need one each. Use a bigger range or lower the node pool maximums."
    else
      check_fail "network.aks_subnet_cidr ${cidr} has ${usable} usable addresses, but up to ${max_nodes} nodes (the autoscalers' maximum plus upgrade surge) need ${needed} -- 31 each with classic Azure CNI. Use a bigger range, lower the node pool maximums, or set network.plugin_mode = \"overlay\" (one address per node)."
    fi
  fi
}

# Azure writes the server's record into the client's zone but doesn't link it
# to the VNet, so something in the VNet has to resolve it already.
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

# Reading the certificate needs a Key Vault data role, which Owner doesn't
# include, so failing to read it is only a warning.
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
  # Warn rather than fail: the client may have a private endpoint the
  # cluster can route to, which Terraform can't see.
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
  check_login
  check_names
  check_postgres_name
  check_resource_group
  check_roles
  check_app_registration
  check_providers
  check_zones
  check_quota
  check_policy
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
    check_ok "TLS: Let's Encrypt issues and renews the certificate for *.${DNS_ZONE}"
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

case ${CHECK_WARNINGS} in
  0) WARNINGS="" ;;
  1) WARNINGS=" 1 warning (⚠) to read." ;;
  *) WARNINGS=" ${CHECK_WARNINGS} warnings (⚠) to read." ;;
esac
if [[ ${CHECK_FAILURES} -gt 0 ]]; then
  echo "${C_RED}✗ Preflight failed: ${CHECK_FAILURES} to fix (✗), ${CHECK_PASSED} OK.${WARNINGS} Fix them and run again. Nothing was created.${C_OFF}"
  exit 1
fi
echo "${C_GREEN}✓ Preflight passed: ${CHECK_PASSED} checks OK.${C_OFF}${WARNINGS}"
