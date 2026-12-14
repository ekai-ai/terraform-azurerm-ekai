# shellcheck shell=bash
# The constants below are used by the scripts that source this:
# shellcheck disable=SC2034
# ──────────────────────────────────────────────────────────────────────────────
# scripts/lib/azure.sh — Azure helpers shared by the scripts
# ──────────────────────────────────────────────────────────────────────────────

# Lowercase, no spaces, for comparing Azure names: a location comes back as
# "northeurope" in some places and "North Europe" in others, and resource
# group names are case-insensitive.
azure_name_key() { tr -d ' ' <<<"$1" | tr '[:upper:]' '[:lower:]'; }

# assign_role <object id> <role> <scope> [<condition>]: gives a service
# principal a role, retrying for half a minute -- a principal or role
# definition created moments ago takes a while to show up. An assignment
# that's already there counts as success (az returns it, whatever its
# condition), so one with another condition -- made by an earlier release,
# before the condition changed -- is replaced first. Returns 1 if it never
# succeeds.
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

# remove_role <object id> <role name> <scope>: removes that role assignment
# if it's there (az's own delete fails when there's nothing to delete, so a
# re-run would look like an error). Returns 1 only if it couldn't look or
# couldn't remove it.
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
# <join role scope to keep> [<DNS zone scope to keep>]: removes the SP's
# "Role Based Access Control Administrator", <join role> and "Private DNS
# Zone Contributor" assignments at any other scope -- what an earlier run
# granted for settings that have changed since (a Key Vault certificate no
# longer used, another VNet or DNS zone, a group no longer shared). Those are
# the only roles looked at; anything else assigned to the SP stays. The
# scopes to keep are newline-separated and compared case-insensitively. Only
# the current subscription is looked at: a grant on a DNS zone in another
# subscription is removed by self-deploy-destroy.sh, not by a later run.
sweep_grants() {
  local sp="$1" join_role="$2" keep_rbac="$3" keep_join="$4" keep_zone="${5:-}" rows id scope role keep
  rows=$(az role assignment list --assignee-object-id "${sp}" --all \
    --query "[?roleDefinitionName=='Role Based Access Control Administrator' || roleDefinitionName=='Private DNS Zone Contributor' || roleDefinitionName=='${join_role}'].[id, scope, roleDefinitionName]" \
    -o tsv 2>/dev/null) || return 1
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

# Built-in role definition IDs, for the conditions above.
KEY_VAULT_SECRETS_USER_ROLE_ID="4633458b-17de-408a-b874-0445c86b69e6"
KEY_VAULT_SECRETS_OFFICER_ROLE_ID="b86a8fe4-44ce-4948-aee5-eccb2c155cd7"
NETWORK_CONTRIBUTOR_ROLE_ID="4d97b98b-1d4f-4787-a291-c67834d212e7"
DNS_ZONE_CONTRIBUTOR_ROLE_ID="befefa01-2a29-4197-83a8-272ff33ce314"
ACR_PULL_ROLE_ID="7f951dda-4ed3-4680-a7ca-43fe172d538d"

# custom_role_json <name> <assignable scope> <description> <actions as a JSON
# array>: the role definition az role definition create/update takes.
custom_role_json() {
  jq -n --arg name "$1" --arg scope "$2" --arg description "$3" --argjson actions "$4" \
    '{Name: $name, Description: $description, Actions: $actions, NotActions: [], AssignableScopes: [$scope]}'
}

# ensure_custom_role <role definition file>: creates the custom role, or
# updates an existing one to match (a re-run after its actions changed).
# On failure, az's error is on stderr.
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

# What the deployer SP needs on a client's VNet outside its own resource
# group (network.vnet_id): read the VNet and its subnets, put the AKS nodes
# and the PostgreSQL server in two of them, and link the database's private
# DNS zone to it. Nothing that changes or deletes anything in the VNet. One
# custom role per env, named after env_name -- role names are unique per
# Entra tenant.
network_join_role_name() { echo "Ekai network join (${1})"; }
NETWORK_JOIN_ROLE_ACTIONS='[
  "Microsoft.Network/virtualNetworks/read",
  "Microsoft.Network/virtualNetworks/join/action",
  "Microsoft.Network/virtualNetworks/subnets/read",
  "Microsoft.Network/virtualNetworks/subnets/join/action"
]'

# ── The env's resource group ─────────────────────────────────────────────────
# A group self-deploy.sh creates carries this tag, its value the env_name it
# was created for. self-deploy-destroy.sh only offers to delete a whole group
# tagged with its own env (or one with nothing of anyone else's left in it);
# the tag is never added to a group that already existed.
EKAI_MANAGED_TAG="ekai-managed"

# resource_group_mode <subscription> <group> <env_name>: how the env stands
# with its resource group.
#   new     doesn't exist yet: self-deploy.sh creates it, tagged
#   ours    created by self-deploy.sh for this env (tagged with it)
#   rerun   not tagged for this env, but holds its Terraform state: an install
#           made before the tag existed, or one in a shared group
#   empty   exists and is empty: made for this env by someone else
#   shared  exists and holds other resources -- another env's group too
# Prints nothing and returns 1 if it can't tell (az failed).
resource_group_mode() {
  local sub="$1" rg="$2" env="$3" exists tag count
  # -o tsv: in the user's own default output format (say, a table) the
  # answer wouldn't read "true" or "false".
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

# shared_resource_group = true: instead of Owner on the group, the deployer SP
# gets this custom role there -- the resource types the root apply creates,
# each managed whole (`<type>/*`, as Azure's own built-in roles do it: an
# explicit list of every AKS or PostgreSQL sub-action would break with each
# API addition) -- plus Role Based Access Control Administrator limited to the
# roles Terraform assigns (DEPLOYER_ASSIGNABLE_ROLE_IDS). RBAC can't tell
# resources apart by who made them, so the SP can still change other
# resources of these types in the group; that's why a group of its own stays
# the default. The privateDnsOperation* entries are how Terraform follows a
# private DNS zone change through; Private DNS Zone Contributor has them too.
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
  "Microsoft.Insights/diagnosticSettings/*"
]'
# Every role an azurerm_role_assignment in the self-service path assigns:
# Key Vault Secrets User/Officer (modules/key_vault, app_workload_identity,
# tls_secret), Network Contributor (modules/aks, client subnet), DNS Zone
# Contributor (modules/bootstrap, modules/aks), AcrPull (modules/acr).
DEPLOYER_ASSIGNABLE_ROLE_IDS=(
  "${KEY_VAULT_SECRETS_USER_ROLE_ID}"
  "${KEY_VAULT_SECRETS_OFFICER_ROLE_ID}"
  "${NETWORK_CONTRIBUTOR_ROLE_ID}"
  "${DNS_ZONE_CONTRIBUTOR_ROLE_ID}"
  "${ACR_PULL_ROLE_ID}"
)
