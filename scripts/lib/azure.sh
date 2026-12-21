# shellcheck shell=bash
# The constants below are used by the scripts that source this:
# shellcheck disable=SC2034
# Lowercase, no spaces, for comparing Azure names: a location comes back as
# "northeurope" in some places and "North Europe" in others, and resource
# group names are case-insensitive.
azure_name_key() { tr -d ' ' <<<"$1" | tr '[:upper:]' '[:lower:]'; }

# assign_role <object id> <role> <scope> [<condition>]: retries because a
# freshly created principal or role definition takes a while to show up. az
# treats an existing assignment as success whatever its condition, so one with
# a different condition is deleted first.
assign_role() {
  local attempt stale
  local args=(--assignee-object-id "$1" --assignee-principal-type ServicePrincipal --role "$2" --scope "$3")
  if [[ -n "${4:-}" ]]; then
    args+=(--condition "$4" --condition-version "2.0")
    # Compared without whitespace: Azure may store it reformatted.
    stale=$(az role assignment list --assignee-object-id "$1" --scope "$3" -o json 2>/dev/null \
      | jq -r --arg role "$2" --arg scope "$3" --arg cond "$4" '
          def squash: gsub("\\s"; "");
          .[] | select(.roleDefinitionName == $role and (.scope | ascii_downcase) == ($scope | ascii_downcase))
          | select((.condition // "" | squash) != ($cond | squash)) | .id') || stale=""
    if [[ -n "${stale}" ]]; then
      # One ID per line; word-splitting them into --ids is the point.
      # shellcheck disable=SC2086
      az role assignment delete --ids ${stale} >/dev/null 2>&1 || return 1
    fi
  fi
  for attempt in 1 2 3 4 5; do
    az role assignment create "${args[@]}" >/dev/null 2>&1 && return 0
    [[ ${attempt} -lt 5 ]] && sleep $((attempt * 3))
  done
  return 1
}

# caller_principal: the az login's object ID and principal type (User or
# ServicePrincipal), tab-separated; nothing if neither resolves.
caller_principal() {
  local id
  if id=$(az ad signed-in-user show --query id -o tsv 2>/dev/null) && [[ -n "${id}" ]]; then
    printf '%s\tUser\n' "${id}"
  elif id=$(az ad sp show --id "$(az account show --query user.name -o tsv 2>/dev/null)" --query id -o tsv 2>/dev/null) && [[ -n "${id}" ]]; then
    printf '%s\tServicePrincipal\n' "${id}"
  fi
}

# grant_state_access <storage account id>: gives the az login Storage Blob
# Data Contributor on a state account. The backend uses Azure AD auth (key
# access is off), and Owner doesn't include a data role. Says what's missing
# if it can't.
grant_state_access() {
  local caller id type err
  caller=$(caller_principal)
  if [[ -z "${caller}" ]]; then
    echo "Couldn't resolve your az login's object ID to give it Storage Blob Data Contributor on $1." >&2
    echo "  Reading the Terraform state there needs it; grant it by hand if you don't hold it, then re-run." >&2
    return 1
  fi
  IFS=$'\t' read -r id type <<<"${caller}"
  # An existing assignment counts as success.
  if ! err=$(az role assignment create --assignee-object-id "${id}" --assignee-principal-type "${type}" \
    --role "Storage Blob Data Contributor" --scope "$1" 2>&1 >/dev/null); then
    echo "Couldn't give you Storage Blob Data Contributor on $1:" >&2
    echo "  $(grep -m1 -v '^WARNING' <<<"${err}" | sed 's/^ERROR: //')" >&2
    echo "  Reading the Terraform state there needs it (or another blob data role). Ask an Owner" >&2
    echo "  (or User Access Administrator) of that account to run this, then re-run:" >&2
    echo "    az role assignment create --assignee-object-id ${id} --assignee-principal-type ${type} \\" >&2
    echo "      --role \"Storage Blob Data Contributor\" --scope \"$1\"" >&2
    return 1
  fi
}

# remove_role <object id> <role name> <scope>: az's own delete fails when
# there's nothing to delete, so this checks first.
remove_role() {
  local ids
  ids=$(az role assignment list --assignee-object-id "$1" --scope "$3" --query "[?roleDefinitionName=='$2'].id" -o tsv 2>/dev/null) || return 1
  if [[ -n "${ids}" ]]; then
    # One ID per line; word-splitting them into --ids is the point.
    # shellcheck disable=SC2086
    az role assignment delete --ids ${ids} >/dev/null 2>&1 || return 1
  fi
}

# sweep_grants <object id> <join role name> <RBAC admin scopes to keep>
# <join role scope to keep> [<DNS zone scope to keep>] [<DNS zone's
# subscription>]: removes those three roles' assignments at any other scope,
# left by an earlier run's settings. Scopes are newline-separated. The current
# subscription is looked at, and for Private DNS Zone Contributor alone also
# the DNS zone's subscription, when given (pass it only if it's another one).
sweep_grants() {
  local sp="$1" join_role="$2" keep_rbac="$3" keep_join="$4" keep_zone="${5:-}" zone_sub="${6:-}" rows more id scope role keep
  rows=$(az role assignment list --assignee-object-id "${sp}" --all \
    --query "[?roleDefinitionName=='Role Based Access Control Administrator' || roleDefinitionName=='Private DNS Zone Contributor' || roleDefinitionName=='${join_role}'].[id, scope, roleDefinitionName]" \
    -o tsv 2>/dev/null) || return 1
  if [[ -n "${zone_sub}" ]]; then
    more=$(az role assignment list --assignee-object-id "${sp}" --all --subscription "${zone_sub}" \
      --query "[?roleDefinitionName=='Private DNS Zone Contributor'].[id, scope, roleDefinitionName]" \
      -o tsv 2>/dev/null) || return 1
    # Only that subscription's own: one above it (a management group) is
    # listed from the current subscription too.
    more=$(awk -v p="/subscriptions/${zone_sub}/" 'index(tolower($0), tolower(p)) == 1' <<<"${more}")
    rows+=$'\n'"${more}"
  fi
  while IFS=$'\t' read -r id scope role; do
    [[ -n "${id}" ]] || continue
    keep="${keep_rbac}"
    [[ "${role}" == "${join_role}" ]] && keep="${keep_join}"
    [[ "${role}" == "Private DNS Zone Contributor" ]] && keep="${keep_zone}"
    if ! grep -Fxiq -- "${scope}" <<<"${keep}"; then
      az role assignment delete --ids "${id}" >/dev/null 2>&1 || return 1
      echo "  removed ${role} on ${scope} (from an earlier run's settings)"
    fi
  done <<<"${rows}"
}

# rbac_admin_condition <role definition GUID>...: the condition that limits
# "Role Based Access Control Administrator" to assigning and removing those
# roles.
rbac_admin_condition() {
  local ids
  ids=$(printf '%s, ' "$@")
  ids=${ids%, }
  echo "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${ids}})) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${ids}}))"
}

# The resource providers self-deploy.sh registers; preflight.sh checks them.
REQUIRED_PROVIDERS=(
  Microsoft.ContainerService
  Microsoft.Compute  # AKS node VMs
  Microsoft.Insights # AKS diagnostic setting + Container Insights data collection rule
  Microsoft.KeyVault
  Microsoft.DBforPostgreSQL
  Microsoft.Network
  Microsoft.ContainerRegistry
  Microsoft.OperationalInsights
  Microsoft.OperationsManagement
  Microsoft.ManagedIdentity
  Microsoft.Storage
)

KEY_VAULT_SECRETS_USER_ROLE_ID="4633458b-17de-408a-b874-0445c86b69e6"
KEY_VAULT_SECRETS_OFFICER_ROLE_ID="b86a8fe4-44ce-4948-aee5-eccb2c155cd7"
NETWORK_CONTRIBUTOR_ROLE_ID="4d97b98b-1d4f-4787-a291-c67834d212e7"
DNS_ZONE_CONTRIBUTOR_ROLE_ID="befefa01-2a29-4197-83a8-272ff33ce314"
ACR_PULL_ROLE_ID="7f951dda-4ed3-4680-a7ca-43fe172d538d"

# custom_role_json <name> <assignable scope> <description> <actions JSON array>
custom_role_json() {
  jq -n --arg name "$1" --arg scope "$2" --arg description "$3" --argjson actions "$4" \
    '{Name: $name, Description: $description, Actions: $actions, NotActions: [], AssignableScopes: [$scope]}'
}

# ensure_custom_role <role definition file>: creates or updates the role.
ensure_custom_role() {
  local name scope err
  name=$(jq -r '.Name' "$1")
  scope=$(jq -r '.AssignableScopes[0]' "$1")
  if [[ -n "$(az role definition list --name "${name}" --scope "${scope}" --query '[0].name' -o tsv 2>/dev/null)" ]]; then
    # az warns that the file has no role id and finds the role by its name
    # instead; only an error is worth showing.
    if ! err=$({ az role definition update --role-definition "@$1" >/dev/null; } 2>&1); then
      grep -v '^WARNING' <<<"${err}" >&2
      return 1
    fi
    return 0
  fi
  az role definition create --role-definition "@$1" >/dev/null
}

# azure_reserved_subnet <name>: Azure keeps the subnet name for its own
# gateways and appliances, so nothing else can go in it.
azure_reserved_subnet() {
  case "$1" in
    GatewaySubnet | AzureFirewallSubnet | AzureFirewallManagementSubnet | AzureBastionSubnet | RouteServerSubnet) return 0 ;;
    *) return 1 ;;
  esac
}

# The deployer SP's role on a client's VNet (network.vnet_id): join only,
# nothing that changes the VNet. Named after env_name because role names are
# unique per Entra tenant.
network_join_role_name() { echo "Ekai network join (${1})"; }
NETWORK_JOIN_ROLE_ACTIONS='[
  "Microsoft.Network/virtualNetworks/read",
  "Microsoft.Network/virtualNetworks/join/action",
  "Microsoft.Network/virtualNetworks/subnets/read",
  "Microsoft.Network/virtualNetworks/subnets/join/action"
]'
# With network.aks_subnet_cidr/postgres_subnet_cidr Terraform creates the two
# subnets in the VNet, and deletes them on destroy. Azure has no way to limit
# that to subnets that don't exist yet, so this covers every subnet of it.
NETWORK_SUBNETS_ROLE_ACTIONS='[
  "Microsoft.Network/virtualNetworks/read",
  "Microsoft.Network/virtualNetworks/join/action",
  "Microsoft.Network/virtualNetworks/subnets/read",
  "Microsoft.Network/virtualNetworks/subnets/join/action",
  "Microsoft.Network/virtualNetworks/subnets/write",
  "Microsoft.Network/virtualNetworks/subnets/delete"
]'

# network_creates_subnets: the settings ask for two subnets created in the
# client's VNet (network.aks_subnet_cidr) rather than two of its own.
network_creates_subnets() { [[ -n "$(cfg_get network.vnet_id)" && -n "$(cfg_get network.aks_subnet_cidr)" ]]; }

# ── The env's resource group ─────────────────────────────────────────────────
# Set (to env_name) only on a group self-deploy.sh creates; self-deploy-destroy.sh
# only offers to delete a whole group tagged with its own env.
EKAI_MANAGED_TAG="ekai-managed"

# resource_group_mode <subscription> <group> <env_name>: returns 1 if az fails.
#   new     doesn't exist yet
#   ours    tagged for this env
#   rerun   untagged, but holds this env's Terraform state
#   empty   exists and is empty
#   shared  exists and holds other resources
resource_group_mode() {
  local sub="$1" rg="$2" env="$3" exists tag count
  # -o tsv: the user's default output format may be a table.
  exists=$(az group exists --subscription "${sub}" --name "${rg}" -o tsv 2>/dev/null) || return 1
  if [[ "${exists}" == "false" ]]; then
    echo new
    return 0
  fi
  tag=$(az group show --subscription "${sub}" --name "${rg}" --query "tags.\"${EKAI_MANAGED_TAG}\"" -o tsv 2>/dev/null) || return 1
  if [[ "${tag}" == "${env}" ]]; then
    echo ours
  elif az storage account show --subscription "${sub}" --resource-group "${rg}" --name "ekaiterraform${env}" >/dev/null 2>&1; then
    echo rerun
  else
    count=$(az resource list --subscription "${sub}" --resource-group "${rg}" --query 'length(@)' -o tsv 2>/dev/null) || return 1
    if [[ "${count}" == "0" ]]; then
      echo empty
    else
      echo shared
    fi
  fi
}

# shared_resource_group = true: the deployer SP gets this role instead of Owner
# on the group. Each type is granted whole (`<type>/*`, as Azure's built-in
# roles do) because listing every sub-action would break with each API
# addition. The privateDnsOperation* entries are how Terraform polls a private
# DNS zone change. AKS's monitoring add-on (oms_agent) writes the Container
# Insights solution and its data collection rule as the caller, so those are
# here too, or the cluster create fails with LinkedAuthorizationFailed.
deployer_role_name() { echo "Ekai deployer (${1})"; }
DEPLOYER_ROLE_ACTIONS='[
  "Microsoft.Resources/subscriptions/resourceGroups/read",
  "Microsoft.ContainerService/managedClusters/*",
  "Microsoft.DBforPostgreSQL/flexibleServers/*",
  "Microsoft.KeyVault/vaults/*",
  "Microsoft.ContainerRegistry/registries/*",
  "Microsoft.ManagedIdentity/userAssignedIdentities/*",
  "Microsoft.Network/virtualNetworks/*",
  "Microsoft.Network/routeTables/*",
  "Microsoft.Network/privateDnsZones/*",
  "Microsoft.Network/privateDnsOperationResults/*",
  "Microsoft.Network/privateDnsOperationStatuses/*",
  "Microsoft.Network/dnsZones/*",
  "Microsoft.OperationalInsights/workspaces/*",
  "Microsoft.OperationsManagement/solutions/*",
  "Microsoft.Insights/dataCollectionRules/*",
  "Microsoft.Insights/dataCollectionRuleAssociations/*",
  "Microsoft.Insights/diagnosticSettings/*"
]'
# Added to DEPLOYER_ROLE_ACTIONS only while the database has, or is to get,
# its delete lock (postgres.delete_lock): it would also let the deployer
# remove other locks in the shared group.
DEPLOYER_LOCK_ACTIONS='["Microsoft.Authorization/locks/read", "Microsoft.Authorization/locks/write", "Microsoft.Authorization/locks/delete"]'
postgres_lock_name() { echo "ekai-${1}-db-delete-lock"; }

# Every role an azurerm_role_assignment in the self-service path assigns.
DEPLOYER_ASSIGNABLE_ROLE_IDS=(
  "${KEY_VAULT_SECRETS_USER_ROLE_ID}"
  "${KEY_VAULT_SECRETS_OFFICER_ROLE_ID}"
  "${NETWORK_CONTRIBUTOR_ROLE_ID}"
  "${DNS_ZONE_CONTRIBUTOR_ROLE_ID}"
  "${ACR_PULL_ROLE_ID}"
)

# token_claims [<subscription>]: the claims of az's ARM access token, as JSON
# (never the token itself); nothing if it can't be read.
token_claims() {
  az account get-access-token ${1:+--subscription "$1"} --query accessToken -o tsv 2>/dev/null \
    | jq -R 'split(".")[1] | gsub("-"; "+") | gsub("_"; "/") | . + ("=" * ((4 - length % 4) % 4)) | @base64d | fromjson' 2>/dev/null || true
}

# permissions <scope>: what your roles let you do at a scope (a subscription
# or resource group ID), all of them, custom and through groups included, as
# Azure's permissions API returns it.
permissions() {
  az rest --method get --only-show-errors \
    --url "https://management.azure.com$1/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" -o json
}

# perms_allow <action>, permissions JSON on stdin: whether one of the roles
# allows the action without excluding it (wildcards as Azure matches them).
perms_allow() {
  jq -e --arg a "$1" '
    def m($p): test("^" + ($p | ascii_downcase | gsub("\\."; "\\.") | gsub("\\*"; ".*")) + "$");
    ($a | ascii_downcase) as $x
    | any(.value[]; . as $e
        | any($e.actions[]?; . as $p | $x | m($p)) and (any($e.notActions[]?; . as $p | $x | m($p)) | not))' >/dev/null
}

# role_names <subscription> <resource group>, role assignments JSON on stdin
# (az role assignment list): yours on the subscription, above it, and on the
# group, for a message.
role_names() {
  jq -r --arg sub "/subscriptions/$1" --arg rg "/subscriptions/$1/resourceGroups/$2" --arg rgname "$2" '
    [.[] | (.scope | ascii_downcase) as $s
     | if $s == "/" or ($s | startswith("/providers/microsoft.management/managementgroups/")) or $s == ($sub | ascii_downcase)
       then "\(.roleDefinitionName) on the subscription"
       elif $s == ($rg | ascii_downcase) then "\(.roleDefinitionName) on \($rgname)"
       else empty end]
    | unique | if . == [] then "no role on either" else join(", ") end'
}
