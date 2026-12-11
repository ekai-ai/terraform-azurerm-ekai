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
# that's already there counts as success (az returns it). Returns 1 if it
# never succeeds.
assign_role() {
  local attempt
  local args=(--assignee-object-id "$1" --assignee-principal-type ServicePrincipal --role "$2" --scope "$3")
  if [[ -n "${4:-}" ]]; then
    args+=(--condition "$4" --condition-version "2.0")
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

# rbac_admin_condition <role definition GUID>: the condition that limits
# "Role Based Access Control Administrator" to assigning and removing that
# one role.
rbac_admin_condition() {
  echo "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$1})) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$1}))"
}

# Built-in role definition IDs, for the conditions above.
KEY_VAULT_SECRETS_USER_ROLE_ID="4633458b-17de-408a-b874-0445c86b69e6"
NETWORK_CONTRIBUTOR_ROLE_ID="4d97b98b-1d4f-4787-a291-c67834d212e7"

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
# custom role per env -- role names are unique per Entra tenant.
network_join_role_name() { echo "Ekai network join (${1})"; }
NETWORK_JOIN_ROLE_ACTIONS='[
  "Microsoft.Network/virtualNetworks/read",
  "Microsoft.Network/virtualNetworks/join/action",
  "Microsoft.Network/virtualNetworks/subnets/read",
  "Microsoft.Network/virtualNetworks/subnets/join/action"
]'
