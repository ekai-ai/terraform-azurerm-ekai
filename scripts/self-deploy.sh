#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# self-deploy.sh  —  Azure self-deployment, made easy
#
# Usage:  ./scripts/self-deploy.sh <ENV>
#   ENV   environment name — must have matching settings in
#         env/<ENV>.tfvars.json or env/<ENV>.tfvars (e.g. customer)
#
# Steps:
#   0. Checks the settings and any certificate you bring (preflight.sh). On a
#      new install, offers to fix zones the subscription can't use.
#   1. Registers the Azure resource providers Terraform needs.
#   2. Creates (or reuses) the resource group, tagged ekai-managed=<env_name>.
#   3. Creates a scoped deployer Service Principal with just the roles
#      Terraform needs (see PERMISSIONS.md).
#   4. Initializes the Terraform state backend.
#   5. Optionally runs the deploy: 2 applies (root, then cicd), after a
#      confirmation.
#
# Requires: az (logged in with subscription-level Azure RBAC rights; no Entra
#           directory role needed), kubectl, jq, dig, terraform, openssl.
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SKIP_DNS_WAIT=0
ALLOW_REPLACE=0
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --skip-dns-wait) SKIP_DNS_WAIT=1 ;;
    --allow-replace) ALLOW_REPLACE=1 ;;
    *) ARGS+=("$arg") ;;
  esac
done
set -- "${ARGS[@]}"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 [--skip-dns-wait] [--allow-replace] <ENV>"
  echo "  ENV              must have matching settings in env/<ENV>.tfvars.json"
  echo "                   or env/<ENV>.tfvars (e.g. customer)"
  echo "  --skip-dns-wait  don't poll for DNS propagation -- print the nameservers"
  echo "                   and continue straight to the cicd apply"
  echo "  --allow-replace  apply even if the plan deletes or replaces something whose"
  echo "                   data doesn't come back (database, Key Vault, cluster, ...)"
  exit 1
fi
ENV="$1"

for bin in az kubectl jq dig terraform openssl; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: '$bin' is required but not installed."; exit 1; }
done

# shell_quote <text>: <text> single-quoted for a command printed for someone
# to paste -- a role condition's "!(" would otherwise set off bash's history
# expansion ("event not found").
shell_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
# shellcheck source=lib/plan.sh
source "${SCRIPT_DIR}/lib/plan.sh"
# shellcheck source=lib/azure.sh
source "${SCRIPT_DIR}/lib/azure.sh"
# shellcheck source=lib/zones.sh
source "${SCRIPT_DIR}/lib/zones.sh"
cfg_load "${ENV}"

echo "════════════════════════════════════════════════════════════════"
echo " Ekai Azure self-deploy — environment: ${ENV}"
echo "════════════════════════════════════════════════════════════════"
echo

SUBSCRIPTION_ID=$(cfg_get subscription_id)
REGION=$(cfg_get region)
RESOURCE_GROUP_NAME=$(cfg_get resource_group_name)
# Custom roles are named after env_name: role names are tenant-wide unique.
ENV_NAME=$(cfg_get env_name)
DNS_ZONE=$(cfg_get dns_zone)
TLS_SOURCE=$(cfg_get tls.source)

az account set --subscription "${SUBSCRIPTION_ID}"

ORIGINAL_ACCOUNT=$(az account show --query user.name -o tsv 2>/dev/null || echo "")
ORIGINAL_ACCOUNT_TYPE=$(az account show --query user.type -o tsv 2>/dev/null || echo "")

# Fail fast instead of a confusing "Insufficient privileges" in Step 3: a
# deployer SP login has no Entra rights. A human login shows user.type "user".
if [[ "${ORIGINAL_ACCOUNT_TYPE}" == "servicePrincipal" ]]; then
  echo "ERROR: az is currently authenticated as a service principal (${ORIGINAL_ACCOUNT})."
  echo "This is almost always last run's scoped deployer SP, left active by a"
  echo "previous self-deploy.sh/self-deploy-destroy.sh run on a different env --"
  echo "it only has Owner on that one env's resource group, nothing else."
  echo "Run 'az login' with your own admin account first, then re-run this script."
  exit 1
fi

echo "==> Subscription: ${SUBSCRIPTION_ID}"
echo "==> Region:       ${REGION}"
echo "==> Currently authenticated as: ${ORIGINAL_ACCOUNT:-<unknown>}"
echo "    (this identity needs subscription-level rights to run this script —"
echo "     it is NOT the identity Terraform will use)"
echo

if [[ "$(cfg_get cicd_provider)" == "none" ]]; then
  echo "==> cicd_provider = \"none\" (self-service) — the cluster/platform"
  echo "    submodules generate DB/ArgoCD credentials directly, no master secret needed."
fi

# A zone setting that would fail a new install comes back in ZONE_FIX: on a
# yes, it's written to the settings file and preflight runs again.
# install.sh sets EKAI_PREFLIGHT_DONE=<env> when preflight already passed for
# this env -- just now in install.sh, or on the earlier run it is retrying.
ZONE_FIX=$(mktemp)
if [[ "${EKAI_PREFLIGHT_DONE:-}" == "${ENV}" ]]; then
  echo "==> Preflight already passed for ${ENV}; not running it again."
else
  # On a failure with a terminal: offer the zone fix if there is one, else
  # let the user fix the settings file and run preflight again.
  while :; do
    : >"${ZONE_FIX}"
    if PREFLIGHT_FIX_FILE="${ZONE_FIX}" "${SCRIPT_DIR}/preflight.sh" "${ENV}"; then
      break
    fi
    echo
    if [[ -s "${ZONE_FIX}" ]] && zones_offer_fix "${CFG_FILE}" "$(cat "${ZONE_FIX}")"; then
      cfg_load "${ENV}"
      echo
      continue
    fi
    if ! { : </dev/tty; } 2>/dev/null; then
      rm -f "${ZONE_FIX}"
      exit 1
    fi
    read -rp "Fix what's marked ✗ in ${CFG_FILE}, then press r to run preflight again, or q to quit [q]: " PREFLIGHT_ANSWER </dev/tty
    case "${PREFLIGHT_ANSWER}" in
      r | R)
        cfg_load "${ENV}"
        echo
        ;;
      *)
        rm -f "${ZONE_FIX}"
        exit 1
        ;;
    esac
  done
fi
rm -f "${ZONE_FIX}"
echo

OUT_DIR="${REPO_ROOT}/.self-deploy"
mkdir -p "${OUT_DIR}"
SECRETS_FILE="${OUT_DIR}/${ENV}-generated-secrets.txt"
: > "${SECRETS_FILE}"
chmod 600 "${SECRETS_FILE}"
echo "# Generated by self-deploy.sh for env=${ENV} — copy into your password manager, then delete this file" >> "${SECRETS_FILE}"

# ── Step 1 — Register required Azure resource providers ──────────────────────
# A new subscription may have these unregistered, which fails the apply late
# with "MissingSubscriptionRegistration". The list is in lib/azure.sh.
echo "──── Step 1/5: Register Azure resource providers ───────────────────"
for PROVIDER in "${REQUIRED_PROVIDERS[@]}"; do
  STATE=$(az provider show --namespace "${PROVIDER}" --query registrationState -o tsv 2>/dev/null || echo "NotRegistered")
  if [[ "${STATE}" != "Registered" ]]; then
    echo "==> Registering ${PROVIDER} (currently: ${STATE})..."
    az provider register --namespace "${PROVIDER}" >/dev/null
  fi
done
echo "==> Waiting for registration to complete..."
UNREGISTERED_PROVIDERS=()
for PROVIDER in "${REQUIRED_PROVIDERS[@]}"; do
  REGISTERED=0
  for _ in $(seq 1 20); do
    STATE=$(az provider show --namespace "${PROVIDER}" --query registrationState -o tsv 2>/dev/null || echo "NotRegistered")
    if [[ "${STATE}" == "Registered" ]]; then
      REGISTERED=1
      break
    fi
    sleep 5
  done
  [[ "${REGISTERED}" -eq 0 ]] && UNREGISTERED_PROVIDERS+=("${PROVIDER}")
done
if [[ ${#UNREGISTERED_PROVIDERS[@]} -eq 0 ]]; then
  echo "✓ Resource providers registered."
else
  echo "⚠ Still not registered after 100s: ${UNREGISTERED_PROVIDERS[*]}"
  echo "  Registration is still processing in the background -- check with:"
  echo "    az provider show --namespace <name> --query registrationState -o tsv"
  echo "  Proceeding anyway; the upcoming terraform apply may fail against"
  echo "  whichever of these isn't actually ready yet. Safe to just re-run"
  echo "  this script if that happens."
fi
echo

# ── Step 2 — Resource group ───────────────────────────────────────────────────
# The ekai-managed tag marks the only kind of group self-deploy-destroy.sh
# offers to delete whole. An existing group's tags are never touched.
echo "──── Step 2/5: Resource group ───────────────────────────────────────"
STATE_STORAGE_ACCOUNT="ekaiterraform$(cfg_get env_name)"
if ! RG_MODE=$(resource_group_mode "${SUBSCRIPTION_ID}" "${RESOURCE_GROUP_NAME}" "$(cfg_get env_name)"); then
  echo "ERROR: couldn't look at resource group ${RESOURCE_GROUP_NAME} -- check that your account can read it."
  exit 1
fi
case "${RG_MODE}" in
  new)
    echo "==> Creating resource group ${RESOURCE_GROUP_NAME}..."
    az group create --name "${RESOURCE_GROUP_NAME}" --location "${REGION}" --tags "${EKAI_MANAGED_TAG}=$(cfg_get env_name)" >/dev/null
    ;;
  shared)
    if ! cfg_bool shared_resource_group; then
      echo "ERROR: ${RESOURCE_GROUP_NAME} holds other resources. Use a resource group of its own, or set shared_resource_group = true (see PERMISSIONS.md)."
      exit 1
    fi
    echo "==> ${RESOURCE_GROUP_NAME} already exists and holds other resources (shared_resource_group = true) — reusing."
    ;;
  *)
    echo "==> ${RESOURCE_GROUP_NAME} already exists — reusing."
    ;;
esac
RG_ID=$(az group show --name "${RESOURCE_GROUP_NAME}" --query id -o tsv)
echo

# ── Step 3 — Deployer Service Principal + roles ───────────────────────────────
echo "──── Step 3/5: Deployer Service Principal ──────────────────────────"
SP_NAME="ekai-terraform-${ENV}"

# --display-name matches by prefix (ekai-terraform-prod would also find
# ekai-terraform-prodeu), so the exact name is picked out of the results.
EXISTING_SP_ID=$(az ad sp list --display-name "${SP_NAME}" --query "[?displayName=='${SP_NAME}'] | [0].id" -o tsv 2>/dev/null || echo "")
if [[ -n "${EXISTING_SP_ID}" && "${EXISTING_SP_ID}" != "null" ]]; then
  echo "==> Service principal ${SP_NAME} already exists — reusing (resetting its credential)."
  CRED_JSON=$(az ad sp credential reset --id "${EXISTING_SP_ID}" --years 2 -o json)
  APP_ID=$(echo "${CRED_JSON}" | jq -r .appId)
  CLIENT_SECRET=$(echo "${CRED_JSON}" | jq -r .password)
  TENANT_ID=$(echo "${CRED_JSON}" | jq -r .tenant)
else
  echo "==> Creating service principal ${SP_NAME} (no role yet — granted below, scoped to this one resource group)..."
  CRED_JSON=$(az ad sp create-for-rbac --name "${SP_NAME}" --years 2 -o json)
  APP_ID=$(echo "${CRED_JSON}" | jq -r .appId)
  CLIENT_SECRET=$(echo "${CRED_JSON}" | jq -r .password)
  TENANT_ID=$(echo "${CRED_JSON}" | jq -r .tenant)
  echo "==> Waiting for the new service principal to propagate through Entra..."
  for _ in $(seq 1 20); do
    if az ad sp show --id "${APP_ID}" >/dev/null 2>&1; then
      echo "✓ Service principal is visible."
      break
    fi
    sleep 3
  done
fi

{
  echo "ARM_CLIENT_ID=${APP_ID}"
  echo "ARM_CLIENT_SECRET=${CLIENT_SECRET}"
  echo "ARM_TENANT_ID=${TENANT_ID}"
  echo "ARM_SUBSCRIPTION_ID=${SUBSCRIPTION_ID}"
} >> "${SECRETS_FILE}"

# Owner, not Contributor, on the one resource group: Terraform creates role
# assignments, which Contributor can't. With shared_resource_group = true the
# SP instead gets a custom role limited to the resource types Ekai creates,
# plus RBAC Administrator limited to the roles Terraform assigns (see
# lib/azure.sh).
SP_OBJECT_ID=$(az ad sp show --id "${APP_ID}" --query id -o tsv)
DEPLOYER_ROLE_NAME=$(deployer_role_name "${ENV_NAME}")

if cfg_bool shared_resource_group; then
  DEPLOYER_ROLE_FILE="${OUT_DIR}/${ENV}-deployer-role.json"
  ROLE_ACTIONS="${DEPLOYER_ROLE_ACTIONS}"
  # Lock rights while the lock is wanted or still there: turning delete_lock
  # off needs them to remove it.
  if cfg_bool postgres.delete_lock \
    || [[ "$(az lock list --resource-group "${RESOURCE_GROUP_NAME}" --subscription "${SUBSCRIPTION_ID}" \
      --query "[?name=='$(postgres_lock_name "${ENV_NAME}")'] | length(@)" -o tsv 2>/dev/null)" != "0" ]]; then
    ROLE_ACTIONS=$(jq -c --argjson more "${DEPLOYER_LOCK_ACTIONS}" '. + $more' <<<"${DEPLOYER_ROLE_ACTIONS}")
  fi
  custom_role_json "${DEPLOYER_ROLE_NAME}" "${RG_ID}" \
    "Manage the resource types an Ekai install creates, in one resource group shared with other things." \
    "${ROLE_ACTIONS}" >"${DEPLOYER_ROLE_FILE}"
  ROLE_ERR=""
  if ! ROLE_ERR=$(ensure_custom_role "${DEPLOYER_ROLE_FILE}" 2>&1) \
    || ! assign_role "${SP_OBJECT_ID}" "${DEPLOYER_ROLE_NAME}" "${RG_ID}" \
    || ! assign_role "${SP_OBJECT_ID}" "Role Based Access Control Administrator" "${RG_ID}" "$(rbac_admin_condition "${DEPLOYER_ASSIGNABLE_ROLE_IDS[@]}")"; then
    echo "ERROR: couldn't give ${SP_NAME} its role on ${RESOURCE_GROUP_NAME}${ROLE_ERR:+ ($(head -1 <<<"${ROLE_ERR}"))}."
    echo "  Your account needs Owner (or User Access Administrator) on ${RESOURCE_GROUP_NAME}."
    exit 1
  fi
  rm -f "${DEPLOYER_ROLE_FILE}"
  if ! remove_role "${SP_OBJECT_ID}" "Owner" "${RG_ID}"; then
    echo "⚠ Couldn't remove the Owner role an earlier run gave ${SP_NAME} on ${RESOURCE_GROUP_NAME}. Remove it by hand:"
    echo "    az role assignment delete --assignee ${SP_OBJECT_ID} --role Owner --scope \"${RG_ID}\""
  fi
  echo "✓ ${SP_NAME} can manage the resource types Ekai creates in ${RESOURCE_GROUP_NAME} and assign the roles Terraform assigns -- not Owner."
else
  # Widening to Owner on what may still be a shared group takes an explicit yes.
  SHARED_BEFORE=""
  if [[ -n "$(az role definition list --name "${DEPLOYER_ROLE_NAME}" --scope "${RG_ID}" --query '[0].name' -o tsv 2>/dev/null)" ]]; then
    SHARED_BEFORE=1
    echo "⚠ An earlier deploy of this env had shared_resource_group = true; this run gives ${SP_NAME} Owner on all of ${RESOURCE_GROUP_NAME} instead."
    read -rp "Continue with Owner? (No: set shared_resource_group = true again and re-run.) [y/N] " WIDEN </dev/tty
    if [[ ! "${WIDEN}" =~ ^[Yy]$ ]]; then
      exit 1
    fi
  fi
  if ! assign_role "${SP_OBJECT_ID}" "Owner" "${RG_ID}"; then
    echo "ERROR: failed to grant Owner on ${RG_ID} to ${SP_NAME} after 5 attempts."
    exit 1
  fi
  echo "✓ Owner on ${RESOURCE_GROUP_NAME} granted to ${SP_NAME}."
  if [[ -n "${SHARED_BEFORE}" ]]; then
    echo "==> Removing the shared-group role an earlier run with shared_resource_group = true set up..."
    if ! { remove_role "${SP_OBJECT_ID}" "Role Based Access Control Administrator" "${RG_ID}" \
      && remove_role "${SP_OBJECT_ID}" "${DEPLOYER_ROLE_NAME}" "${RG_ID}" \
      && az role definition delete --name "${DEPLOYER_ROLE_NAME}" --scope "${RG_ID}" >/dev/null 2>&1; }; then
      echo "⚠ Couldn't remove all of it (Owner covers everything anyway). Remove '${DEPLOYER_ROLE_NAME}' and Role Based Access Control Administrator on ${RESOURCE_GROUP_NAME} from ${SP_NAME} by hand."
    fi
  fi
fi
echo

# tls.source = "key_vault": Terraform grants ESO "Key Vault Secrets User" on
# the client's certificate, so the SP gets RBAC Administrator on that one
# certificate, conditioned to that role only. Granted here because ESO's
# identity doesn't exist until Terraform creates it.
if [[ "${TLS_SOURCE}" == "key_vault" ]]; then
  TLS_KV_SCOPE="$(cfg_get tls.key_vault_id)/secrets/$(cfg_get tls.key_vault_certificate_name)"
  TLS_KV_CONDITION=$(rbac_admin_condition "${KEY_VAULT_SECRETS_USER_ROLE_ID}")
  echo "==> tls.source = key_vault -- letting ${SP_NAME} grant ESO read access to your certificate..."
  if ! assign_role "${SP_OBJECT_ID}" "Role Based Access Control Administrator" "${TLS_KV_SCOPE}" "${TLS_KV_CONDITION}"; then
    echo "ERROR: couldn't grant ${SP_NAME} access on ${TLS_KV_SCOPE}."
    echo "  Your account needs Owner (or User Access Administrator) on that Key Vault."
    echo "  If someone else administers it, ask them to run this, then re-run this script:"
    echo "    az role assignment create --assignee-object-id ${SP_OBJECT_ID} --assignee-principal-type ServicePrincipal \\"
    echo "      --role \"Role Based Access Control Administrator\" --scope \"${TLS_KV_SCOPE}\" \\"
    echo "      --condition $(shell_quote "${TLS_KV_CONDITION}") --condition-version 2.0"
    exit 1
  fi
  echo "✓ ${SP_NAME} can grant read access to that one certificate, nothing else in the vault."
  echo
fi

# network.vnet_id in another resource group: the SP gets a custom role with
# only reads and joins on the VNet, and RBAC Administrator on the AKS subnet
# conditioned to Network Contributor (which Terraform gives AKS). When
# Terraform creates the two subnets, the role can also create and delete
# subnets, and RBAC Administrator is on the VNet: the subnet doesn't exist yet.
VNET_ID=$(cfg_get network.vnet_id)
if [[ -n "${VNET_ID}" ]]; then
  VNET_RG=$(cut -d/ -f5 <<<"${VNET_ID}")
  if [[ "$(azure_name_key "${VNET_RG}")" == "$(azure_name_key "${RESOURCE_GROUP_NAME}")" ]]; then
    echo "==> network.vnet_id is in ${RESOURCE_GROUP_NAME} -- ${SP_NAME}'s role there covers it."
  else
    NETWORK_ROLE_NAME=$(network_join_role_name "${ENV_NAME}")
    NETWORK_ROLE_FILE="${OUT_DIR}/${ENV}-network-join-role.json"
    SUBNET_RBAC_CONDITION=$(rbac_admin_condition "${NETWORK_CONTRIBUTOR_ROLE_ID}")
    if network_creates_subnets; then
      AKS_SUBNET_ID="${VNET_ID}"
      AKS_SUBNET_WHAT="create and delete subnets in ${VNET_ID##*/} and grant AKS Network Contributor on its own"
      custom_role_json "${NETWORK_ROLE_NAME}" "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${VNET_RG}" \
        "Read and join one VNet and create and delete its subnets: lets the ekai deployer add subnets for AKS and PostgreSQL, put them in, and link a private DNS zone to it." \
        "${NETWORK_SUBNETS_ROLE_ACTIONS}" >"${NETWORK_ROLE_FILE}"
    else
      AKS_SUBNET_ID=$(cfg_get network.aks_subnet_id)
      AKS_SUBNET_WHAT="grant AKS Network Contributor on ${AKS_SUBNET_ID##*/}"
      custom_role_json "${NETWORK_ROLE_NAME}" "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${VNET_RG}" \
        "Read and join one VNet: lets the ekai deployer put AKS and PostgreSQL in its subnets and link a private DNS zone to it. Nothing that changes or deletes anything." \
        "${NETWORK_JOIN_ROLE_ACTIONS}" >"${NETWORK_ROLE_FILE}"
    fi

    echo "==> network.vnet_id -- letting ${SP_NAME} use your VNet ${VNET_ID##*/}..."
    ROLE_ERR=""
    if ROLE_ERR=$(ensure_custom_role "${NETWORK_ROLE_FILE}" 2>&1) \
      && assign_role "${SP_OBJECT_ID}" "${NETWORK_ROLE_NAME}" "${VNET_ID}" \
      && assign_role "${SP_OBJECT_ID}" "Role Based Access Control Administrator" "${AKS_SUBNET_ID}" "${SUBNET_RBAC_CONDITION}"; then
      rm -f "${NETWORK_ROLE_FILE}"
      echo "✓ ${SP_NAME} can read and join ${VNET_ID##*/} and ${AKS_SUBNET_WHAT}, nothing else there."
      echo
    else
      echo "ERROR: couldn't give ${SP_NAME} access to ${VNET_ID##*/}${ROLE_ERR:+ ($(head -1 <<<"${ROLE_ERR}"))}."
      echo "  Your account needs Owner (or User Access Administrator) on its resource group, ${VNET_RG}."
      echo "  If someone else administers it, ask them to run this, then re-run this script:"
      echo "    az role definition create --role-definition @${NETWORK_ROLE_FILE}"
      echo "    az role assignment create --assignee-object-id ${SP_OBJECT_ID} --assignee-principal-type ServicePrincipal \\"
      echo "      --role \"${NETWORK_ROLE_NAME}\" --scope \"${VNET_ID}\""
      echo "    az role assignment create --assignee-object-id ${SP_OBJECT_ID} --assignee-principal-type ServicePrincipal \\"
      echo "      --role \"Role Based Access Control Administrator\" --scope \"${AKS_SUBNET_ID}\" \\"
      echo "      --condition $(shell_quote "${SUBNET_RBAC_CONDITION}") --condition-version 2.0"
      exit 1
    fi
  fi
fi

# Azure only puts the server's record in your private DNS zone when whoever
# creates or updates the server can manage that zone.
PG_DNS_ZONE_ID=$(cfg_get network.postgres_private_dns_zone_id)
PG_DNS_ZONE_SCOPE=""
# Set when the zone is in another subscription, which the sweep then checks too.
PG_DNS_ZONE_SUB=""
if [[ -n "${PG_DNS_ZONE_ID}" ]]; then
  if [[ "$(azure_name_key "$(cut -d/ -f3,5 <<<"${PG_DNS_ZONE_ID}")")" == "$(azure_name_key "${SUBSCRIPTION_ID}/${RESOURCE_GROUP_NAME}")" ]]; then
    echo "==> network.postgres_private_dns_zone_id is in ${RESOURCE_GROUP_NAME} -- ${SP_NAME}'s role there covers it."
  else
    PG_DNS_ZONE_SCOPE="${PG_DNS_ZONE_ID}"
    if [[ "$(azure_name_key "$(cut -d/ -f3 <<<"${PG_DNS_ZONE_ID}")")" != "$(azure_name_key "${SUBSCRIPTION_ID}")" ]]; then
      PG_DNS_ZONE_SUB=$(cut -d/ -f3 <<<"${PG_DNS_ZONE_ID}")
    fi
    echo "==> network.postgres_private_dns_zone_id -- letting ${SP_NAME} add PostgreSQL's record to ${PG_DNS_ZONE_ID##*/}..."
    if ! assign_role "${SP_OBJECT_ID}" "Private DNS Zone Contributor" "${PG_DNS_ZONE_ID}"; then
      echo "ERROR: couldn't grant ${SP_NAME} Private DNS Zone Contributor on ${PG_DNS_ZONE_ID}."
      echo "  Your account needs Owner (or User Access Administrator) on that zone."
      echo "  If someone else administers it, ask them to run this, then re-run this script:"
      echo "    az role assignment create --assignee-object-id ${SP_OBJECT_ID} --assignee-principal-type ServicePrincipal \\"
      echo "      --role \"Private DNS Zone Contributor\" --scope \"${PG_DNS_ZONE_ID}\""
      exit 1
    fi
    echo "✓ ${SP_NAME} can manage ${PG_DNS_ZONE_ID##*/}, nothing else there."
    echo
  fi
fi

# Grants from an earlier run's settings are swept after the root apply (a
# leftover one on a certificate lets the SP read its private key). Not before:
# Terraform may still need them to remove what it assigned with them.
KEEP_RBAC_SCOPES=""
KEEP_JOIN_SCOPE=""
if [[ "${TLS_SOURCE}" == "key_vault" ]]; then
  KEEP_RBAC_SCOPES="${TLS_KV_SCOPE}"$'\n'
fi
if [[ -n "${VNET_ID}" && "$(azure_name_key "${VNET_RG}")" != "$(azure_name_key "${RESOURCE_GROUP_NAME}")" ]]; then
  KEEP_RBAC_SCOPES+="${AKS_SUBNET_ID}"$'\n'
  KEEP_JOIN_SCOPE="${VNET_ID}"
fi
if cfg_bool shared_resource_group; then
  KEEP_RBAC_SCOPES+="${RG_ID}"$'\n'
fi

# purge_vault_on_destroy only. Deleted vaults have no resource-group segment
# in their ARM ID, so purge can only be granted at subscription scope: a
# custom role with just these two actions, one per subscription.
if cfg_bool purge_vault_on_destroy; then
  echo "==> purge_vault_on_destroy = true -- granting the subscription-scoped Key Vault purge role..."
  PURGE_ROLE_NAME="Ekai Key Vault Purge (self-service)"

  EXISTING_ROLE=$(az role definition list --name "${PURGE_ROLE_NAME}" --scope "/subscriptions/${SUBSCRIPTION_ID}" --query "[0].name" -o tsv 2>/dev/null || echo "")
  if [[ -n "${EXISTING_ROLE}" && "${EXISTING_ROLE}" != "null" ]]; then
    echo "==> Custom role '${PURGE_ROLE_NAME}' already exists in this subscription -- reusing."
  else
    echo "==> Creating custom role '${PURGE_ROLE_NAME}'..."
    az role definition create --role-definition "{
      \"Name\": \"${PURGE_ROLE_NAME}\",
      \"Description\": \"Minimum rights to read and purge a soft-deleted Key Vault -- this Azure resource type has no resource-group-scoped equivalent, only subscription scope or higher.\",
      \"Actions\": [
        \"Microsoft.KeyVault/locations/deletedVaults/read\",
        \"Microsoft.KeyVault/locations/deletedVaults/purge/action\"
      ],
      \"NotActions\": [],
      \"AssignableScopes\": [\"/subscriptions/${SUBSCRIPTION_ID}\"]
    }" >/dev/null
  fi

  if ! assign_role "${SP_OBJECT_ID}" "${PURGE_ROLE_NAME}" "/subscriptions/${SUBSCRIPTION_ID}"; then
    echo "ERROR: failed to grant '${PURGE_ROLE_NAME}' on /subscriptions/${SUBSCRIPTION_ID} to ${SP_NAME} after 5 attempts."
    exit 1
  fi
  echo "✓ Key Vault purge role granted to ${SP_NAME}."
else
  echo "==> purge_vault_on_destroy not set to true -- skipping the subscription-scoped Key Vault purge role (default, expected for customer deployments)."
fi
echo

echo "──── Step 4/5: State backend ───────────────────────────────────────"
"${SCRIPT_DIR}/init-state-backend.sh" "${ENV}"

# use_azuread_auth needs a data role; Owner doesn't include one.
STATE_STORAGE_ACCOUNT_ID=$(az storage account show --name "${STATE_STORAGE_ACCOUNT}" --resource-group "${RESOURCE_GROUP_NAME}" --query id -o tsv)
if ! assign_role "${SP_OBJECT_ID}" "Storage Blob Data Contributor" "${STATE_STORAGE_ACCOUNT_ID}"; then
  echo "ERROR: failed to grant Storage Blob Data Contributor on ${STATE_STORAGE_ACCOUNT} to ${SP_NAME} after 5 attempts."
  exit 1
fi
echo "✓ ${SP_NAME} can read and write the Terraform state."
echo

echo "──── Step 5/5: Deploy infrastructure ───────────────────────────────"
echo "Everything above is prep — no cluster infrastructure has been created yet."
echo "This next step creates real Azure resources (VNet, AKS, Postgres, ...) and costs money."
echo
read -rp "Run the Terraform deploy now (2 applies — bootstrap+cluster+platform, then cicd)? [y/N] " CONFIRM </dev/tty
if [[ ! "${CONFIRM}" =~ ^[Yy]$ ]]; then
  echo
  echo "Skipped. When you're ready, deploy locally:"
  echo "  export ARM_CLIENT_ID=${APP_ID}"
  echo "  export ARM_CLIENT_SECRET=<see ${SECRETS_FILE}>"
  echo "  export ARM_TENANT_ID=${TENANT_ID}"
  echo "  export ARM_SUBSCRIPTION_ID=${SUBSCRIPTION_ID}"
  echo "  cd ${REPO_ROOT}/examples/self-deploy/root"
  echo "  terraform init -backend-config=../../../env/backend-${ENV}.tfbackend"
  echo "  terraform apply -var-file=${CFG_FILE}"
  echo "  cd ../cicd"
  echo "  terraform init -backend-config=../../../env/backend-${ENV}-cicd.tfbackend"
  echo "  terraform apply -var-file=${CFG_FILE}"
  echo
  echo "Generated credentials are saved at: ${SECRETS_FILE}"
  echo "Copy them into your password manager, then delete the file."
  exit 0
fi

export ARM_CLIENT_ID="${APP_ID}"
export ARM_CLIENT_SECRET="${CLIENT_SECRET}"
export ARM_TENANT_ID="${TENANT_ID}"
export ARM_SUBSCRIPTION_ID="${SUBSCRIPTION_ID}"

# Throwaway az config dir and kubeconfig keep your own login and
# ~/.kube/config untouched.
ADMIN_AZURE_CONFIG_DIR="${AZURE_CONFIG_DIR:-${HOME}/.azure}"
SP_AZURE_CONFIG_DIR=$(mktemp -d)
TMP_KUBECONFIG=$(mktemp)
# Saved plans hold secrets in clear text, so they live here too.
PLAN_DIR=$(mktemp -d)
cleanup_deployer_session() {
  rm -rf "${SP_AZURE_CONFIG_DIR:?}" "${PLAN_DIR:?}"
  rm -f "${TMP_KUBECONFIG:?}"
}
trap cleanup_deployer_session EXIT
export AZURE_CONFIG_DIR="${SP_AZURE_CONFIG_DIR}"
export KUBECONFIG="${TMP_KUBECONFIG}"

echo "==> Waiting for the new credential to propagate..."
CREDENTIAL_PROPAGATED=0
for _ in $(seq 1 20); do
  if ARM_CLIENT_ID="${APP_ID}" ARM_CLIENT_SECRET="${CLIENT_SECRET}" ARM_TENANT_ID="${TENANT_ID}" ARM_SUBSCRIPTION_ID="${SUBSCRIPTION_ID}" \
     az login --service-principal -u "${APP_ID}" -p "${CLIENT_SECRET}" --tenant "${TENANT_ID}" >/dev/null 2>&1; then
    echo "✓ Credential is active."
    az account set --subscription "${SUBSCRIPTION_ID}"
    CREDENTIAL_PROPAGATED=1
    break
  fi
  sleep 5
done
if [[ "${CREDENTIAL_PROPAGATED}" -eq 0 ]]; then
  echo "⚠ Credential still not accepted after 100s -- proceeding anyway, but"
  echo "  the upcoming terraform apply may fail authenticating as the deployer"
  echo "  SP if it's genuinely not propagated yet. Safe to just re-run this"
  echo "  script if that happens."
fi

# The new state role can take minutes to apply; init 403s until then.
echo "==> Waiting for the deployer SP's access to the Terraform state..."
STATE_ACCESS=0
for _ in $(seq 1 30); do
  if az storage blob list --account-name "${STATE_STORAGE_ACCOUNT}" --container-name ekaitfstate --auth-mode login --num-results 1 >/dev/null 2>&1; then
    STATE_ACCESS=1
    break
  fi
  sleep 10
done
if [[ "${STATE_ACCESS}" -eq 1 ]]; then
  echo "✓ State storage is reachable."
else
  echo "⚠ Still no access to ${STATE_STORAGE_ACCOUNT} after 5 minutes -- terraform init may"
  echo "  fail with a 403. If it does, re-run this script in a few minutes."
fi

# The app secret is never overwritten (ignore_changes in modules/platform), so
# installs from before MinIO's removal still carry its settings.
remove_legacy_minio_settings() {
  local vault="$1" name="$2" secret_json secret_file
  if ! secret_json=$(az keyvault secret show --vault-name "${vault}" --name "${name}" -o json 2>/dev/null); then
    echo "⚠ Could not read the ${name} secret from ${vault} -- skipping the MinIO settings cleanup."
    return 0
  fi
  [[ "$(jq -r '.value | fromjson | .USE_MINIO // empty' <<<"${secret_json}" 2>/dev/null)" == "true" ]] || return 0

  echo "==> Removing leftover MinIO settings from the ${name} secret (MinIO is no longer deployed)..."
  secret_file=$(mktemp)
  chmod 600 "${secret_file}"
  jq -c '.value | fromjson | del(.MINIO_ENDPOINT_URL, .MINIO_ACCESS_KEY, .MINIO_SECRET_ACCESS_KEY, .EKAI_BUCKET) | .USE_MINIO = "false"' <<<"${secret_json}" >"${secret_file}"
  # A new version has no tags (a plan diff), so carry them over. Positional
  # params as the array: macOS bash 3.2 has no mapfile and trips on empty
  # arrays under set -u.
  set --
  while IFS= read -r tag; do set -- "$@" "${tag}"; done < <(jq -r '(.tags // {}) | to_entries[] | "\(.key)=\(.value)"' <<<"${secret_json}")
  if az keyvault secret set --vault-name "${vault}" --name "${name}" --file "${secret_file}" --encoding utf-8 --content-type application/json --tags "$@" >/dev/null; then
    echo "✓ MinIO settings removed."
  else
    echo "⚠ Could not update the ${name} secret. In ${vault}, delete MINIO_ENDPOINT_URL, MINIO_ACCESS_KEY, MINIO_SECRET_ACCESS_KEY and EKAI_BUCKET from it and set USE_MINIO to \"false\"."
  fi
  rm -f "${secret_file}"
}

# Errors from a new cluster's API server, or a dropped connection, that a
# second apply gets past: nothing is wrong with the settings.
TRANSIENT_APPLY_ERRORS='Client\.Timeout|failed to download openapi|context deadline exceeded|http2: client connection lost|connection reset by peer|TLS handshake timeout|HTTP response was nil|i/o timeout'

# A Helm install cut off by one of those errors stays "pending-install" in
# the cluster but never reaches Terraform's state, so the next apply fails
# with "cannot re-use a name that is still in use". Removes the release
# record of such unfinished first installs (revision 1 only) so the retry
# installs them again; their objects carry Helm's labels and are adopted.
# Succeeds only if it removed one.
clear_unfinished_helm_installs() {
  local ns name cleared=1
  az aks get-credentials --name "$(cfg_get cluster_name)" --resource-group "${RESOURCE_GROUP_NAME}" \
    --file "${KUBECONFIG}" --overwrite-existing >/dev/null 2>&1 || return 1
  while read -r ns name; do
    [[ "${name}" == sh.helm.release.v1.*.v1 ]] || continue
    name=${name#sh.helm.release.v1.}
    echo "==> Clearing the unfinished Helm install of ${name%.v1} in ${ns}"
    kubectl delete secret -n "${ns}" "sh.helm.release.v1.${name}" >/dev/null 2>&1 && cleared=0
  done < <(kubectl get secret -A -l owner=helm,status=pending-install \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
  return "${cleared}"
}

# plan_and_apply <name>: plan, check, apply; up to two more tries, a minute
# apart, when the apply failed only on one of the errors above.
plan_and_apply() {
  local attempt log="${PLAN_DIR}/$1.log"
  for attempt in 1 2 3; do
    if plan_and_apply_once "$1" 2>&1 | tee "${log}"; then
      return 0
    fi
    [[ ${attempt} -eq 3 ]] && exit 1
    if grep -qE "${TRANSIENT_APPLY_ERRORS}" "${log}"; then
      echo
      echo "==> The apply hit a timeout talking to Azure or the cluster (attempt ${attempt}/3) -- that's usually a new"
      echo "    cluster's API server settling in. Trying again in 60s; what was created is kept."
      sleep 60
      clear_unfinished_helm_installs || true
    # A release an earlier timeout left half-installed: worth a retry only if
    # it was that and got cleared. A deployed or failed release with the name
    # would just fail the same way again.
    elif grep -q "cannot re-use a name that is still in use" "${log}" && clear_unfinished_helm_installs; then
      echo "==> Trying again (attempt $((attempt + 1))/3)."
    else
      exit 1
    fi
  done
}

# Stops before applying a plan that deletes or replaces data that doesn't
# come back (lib/plan.sh): a settings change can do that.
plan_and_apply_once() {
  local plan_file="${PLAN_DIR}/$1.tfplan" destructive tainted
  # Runs as an if condition in plan_and_apply, where set -e is off: each
  # step returns on failure itself.
  terraform plan -input=false -compact-warnings -var-file="${CFG_FILE}" -out="${plan_file}" || return 1
  destructive=$(plan_destructive_changes "${plan_file}") || return 1
  if [[ -n "${destructive}" && "${ALLOW_REPLACE}" -ne 1 ]]; then
    echo
    echo "ERROR: this plan would delete or replace things whose data doesn't come back:"
    echo "${destructive}" | sed 's/^/  /'
    echo "  Usually a setting changed that can only be applied by recreating them."
    echo "  Nothing was changed. Undo that setting -- or, if losing that data is"
    echo "  really intended, re-run with --allow-replace."
    return 1
  fi
  tainted=$(plan_destructive_changes "${plan_file}" tainted) || return 1
  if [[ -n "${tainted}" ]]; then
    echo
    echo "⚠ Replacing these, which Terraform has marked tainted -- a create that an"
    echo "  earlier run didn't finish, or a terraform taint by hand:"
    echo "${tainted}" | sed 's/^/  /'
  fi
  terraform apply -input=false -compact-warnings "${plan_file}" || return 1
}

# Older state names gavinbunney/kubectl. Skipped on empty state: state
# subcommands exit 1 there, which set -e would turn into an exit.
migrate_kubectl_provider() {
  if [[ -n "$(terraform state list 2>/dev/null)" ]]; then
    terraform state replace-provider -auto-approve \
      registry.terraform.io/gavinbunney/kubectl registry.terraform.io/alekc/kubectl >/dev/null
  fi
}

echo
echo "════════ terraform apply (bootstrap + cluster + platform) ════════"
cd "${REPO_ROOT}/examples/self-deploy/root"
terraform init -upgrade -reconfigure -backend-config="../../../env/backend-${ENV}.tfbackend"
migrate_kubectl_provider
plan_and_apply root
# As your own login: the deployer SP can't remove its own role assignments.
if ! (export AZURE_CONFIG_DIR="${ADMIN_AZURE_CONFIG_DIR}" && sweep_grants "${SP_OBJECT_ID}" "$(network_join_role_name "${ENV_NAME}")" "${KEEP_RBAC_SCOPES}" "${KEEP_JOIN_SCOPE}" "${PG_DNS_ZONE_SCOPE}" "${PG_DNS_ZONE_SUB}"); then
  echo "⚠ Couldn't check ${SP_NAME} for grants an earlier run made outside ${RESOURCE_GROUP_NAME}; nothing was removed."
fi
remove_legacy_minio_settings "$(terraform output -raw key_vault_name)" "$(terraform output -raw secrets_name)"

# A new zone needs delegating at the registrar by hand. Until then nothing
# resolves and the Let's Encrypt DNS-01 challenge can't succeed, though the
# apply itself does.
if cfg_bool manage_dns_zone; then
  ZONE_NS=$(terraform output -json dns_zone_name_servers 2>/dev/null | jq -r '.[]' | sed 's/\.$//' | sort)
  if [[ -n "${ZONE_NS}" ]]; then
    echo
    echo "════════ DNS delegation required ════════"
    echo "Terraform just created a DNS zone for ${DNS_ZONE}. Add an NS record for"
    echo "${DNS_ZONE} at your domain registrar (or your parent DNS zone) pointing"
    echo "at each of these nameservers:"
    echo "${ZONE_NS}" | sed 's/^/  /'
    echo
    if [[ "${SKIP_DNS_WAIT}" -eq 1 ]]; then
      echo "==> DNS wait skipped."
    else
      read -rp "Press Enter once you've added it (Ctrl-C to do this later and re-run) " _ </dev/tty
      echo "==> Checking DNS delegation (this can take several minutes to propagate)..."
      for i in $(seq 1 40); do
        # || true: with pipefail, a dig timeout (exit 9) would end the script.
        RESOLVED=$(dig +short NS "${DNS_ZONE}" @8.8.8.8 2>/dev/null | sed 's/\.$//' | sort || true)
        if [[ -n "${RESOLVED}" && "${RESOLVED}" == "${ZONE_NS}" ]]; then
          echo "✓ DNS delegation confirmed."
          break
        fi
        echo "  Not propagated yet (attempt ${i}/40) — waiting 15s..."
        sleep 15
      done
      if [[ "${RESOLVED}" != "${ZONE_NS}" ]]; then
        echo "⚠ Still not resolving after 10 minutes — the ArgoCD/app URLs won't"
        echo "  work (and a Let's Encrypt cert can't be issued) until this"
        echo "  delegation is correct. cert-manager retries automatically in the"
        echo "  background once it is; no need to re-run this script for that."
      fi
    fi
  fi
fi

echo
echo "════════ terraform apply (cicd) ════════"
cd "${REPO_ROOT}/examples/self-deploy/cicd"
terraform init -upgrade -reconfigure -backend-config="../../../env/backend-${ENV}-cicd.tfbackend"
migrate_kubectl_provider
plan_and_apply cicd

cd "${REPO_ROOT}/examples/self-deploy/root"
TLS_NAME=$(terraform output -raw tls_name)
TLS_NAMESPACE=$(terraform output -raw tls_source_namespace)
AKS_CLUSTER_NAME=$(terraform output -raw aks_cluster_name)
echo
echo "==> Fetching cluster credentials..."
az aks get-credentials --name "${AKS_CLUSTER_NAME}" --resource-group "${RESOURCE_GROUP_NAME}" --file "${KUBECONFIG}" --overwrite-existing >/dev/null

TLS_READY=false
if [[ "${TLS_SOURCE}" == "letsencrypt" ]]; then
  echo "==> Waiting for the wildcard TLS certificate to be issued..."
  for _ in $(seq 1 4); do
    if [[ "$(kubectl get certificate "${TLS_NAME}" -n cert-manager -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == "True" ]]; then
      TLS_READY=true
      break
    fi
    sleep 30
  done

  if [[ "${TLS_READY}" != "true" ]]; then
    # cert-manager's DNS-01 self-check can get stuck on a stale cache.
    echo "⚠ Not ready after 2 minutes -- forcing a fresh cert-manager attempt..."
    kubectl delete order -n cert-manager --all --ignore-not-found=true >/dev/null 2>&1 || true
    kubectl delete pod -n cert-manager -l app.kubernetes.io/component=controller --ignore-not-found=true >/dev/null 2>&1 || true
    kubectl wait --for=condition=Ready pod -n cert-manager -l app.kubernetes.io/component=controller --timeout=90s >/dev/null 2>&1 || true

    for _ in $(seq 1 6); do
      if [[ "$(kubectl get certificate "${TLS_NAME}" -n cert-manager -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == "True" ]]; then
        TLS_READY=true
        break
      fi
      sleep 30
    done
  fi

  if [[ "${TLS_READY}" == "true" ]]; then
    echo "✓ TLS certificate issued."
  else
    echo "⚠ TLS certificate still not ready -- ArgoCD/app URLs will show cert errors"
    echo "  until it resolves on its own. Check: kubectl get certificate ${TLS_NAME} -n cert-manager"
  fi
else
  # key_vault: ESO's new role assignment can take minutes to take effect.
  echo "==> Waiting for your certificate to reach the cluster (${TLS_NAMESPACE}/${TLS_NAME})..."
  for _ in $(seq 1 20); do
    if [[ -n "$(kubectl get secret "${TLS_NAME}" -n "${TLS_NAMESPACE}" -o jsonpath='{.data.tls\.crt}' 2>/dev/null)" ]]; then
      TLS_READY=true
      break
    fi
    sleep 15
  done

  if [[ "${TLS_READY}" == "true" ]]; then
    # preflight.sh's checks again, on what the ingresses will serve.
    # shellcheck source=lib/checks.sh
    source "${SCRIPT_DIR}/lib/checks.sh"
    # shellcheck source=lib/tls.sh
    source "${SCRIPT_DIR}/lib/tls.sh"
    # Holds the private key; inside PLAN_DIR so the EXIT trap removes it.
    TLS_CHECK_DIR=$(mktemp -d "${PLAN_DIR}/tls.XXXXXX")
    kubectl get secret "${TLS_NAME}" -n "${TLS_NAMESPACE}" -o jsonpath='{.data.tls\.crt}' | openssl base64 -d -A >"${TLS_CHECK_DIR}/tls.crt"
    kubectl get secret "${TLS_NAME}" -n "${TLS_NAMESPACE}" -o jsonpath='{.data.tls\.key}' | openssl base64 -d -A >"${TLS_CHECK_DIR}/tls.key"
    echo "==> Checking the certificate the ingresses will serve:"
    PREFLIGHT_VERBOSE=1 tls_check_pem "${TLS_CHECK_DIR}/tls.crt" "${TLS_CHECK_DIR}/tls.key" "${DNS_ZONE}" \
      "portal.${DNS_ZONE}" "backend.${DNS_ZONE}" "erd.${DNS_ZONE}" "$(cfg_get argocd_ingress_host)"
    rm -rf "${TLS_CHECK_DIR:?}"
    if [[ ${CHECK_FAILURES} -gt 0 ]]; then
      echo "⚠ The certificate in the cluster has the problem(s) marked ✗ above -- browsers will reject it."
      echo "  Fix the certificate at its source (your Key Vault or your files), then re-run this script."
    fi
  else
    echo "⚠ Your certificate still isn't in the cluster after 5 minutes -- ArgoCD/app URLs"
    echo "  will show cert errors until it is."
    if [[ "${TLS_SOURCE}" == "key_vault" ]]; then
      echo "  ESO's status says why: kubectl describe externalsecret ${TLS_NAME} -n ${TLS_NAMESPACE}"
      echo "  Usual causes: the role assignment is still taking effect (ESO keeps retrying),"
      echo "  or the vault's firewall blocks the cluster. The cluster's outbound IP, to allow"
      echo "  on the vault (run as your admin account):"
      echo "    az network public-ip show --query ipAddress -o tsv --ids \$(az aks show -g ${RESOURCE_GROUP_NAME} -n ${AKS_CLUSTER_NAME} --query 'networkProfile.loadBalancerProfile.effectiveOutboundIPs[0].id' -o tsv)"
    fi
  fi
fi

# A Ready source cert doesn't mean reflector has copied it, or that the
# ArgoCD Ingress still names it: on drift nginx silently serves its fake cert.
# After a tls.source switch, reflector keeps the old source's copies until it
# re-lists (hourly), so stale copies are deleted and reflector restarted.
reflected_from_source() {
  [[ "$(kubectl get secret "${TLS_NAME}" -n "$1" -o jsonpath='{.metadata.annotations.reflector\.v1\.k8s\.emberstack\.com/reflects}' 2>/dev/null)" == "${TLS_NAMESPACE}/${TLS_NAME}" ]]
}
if [[ "${TLS_READY}" == "true" ]]; then
  ARGOCD_NAMESPACE=$(terraform output -raw argocd_namespace)
  APP_NAMESPACE=$(cfg_get namespace)
  echo "==> Waiting for the certificate's copies in ${ARGOCD_NAMESPACE} and ${APP_NAMESPACE}..."
  REFLECTED_READY=false
  for attempt in $(seq 1 20); do
    if reflected_from_source "${ARGOCD_NAMESPACE}" && reflected_from_source "${APP_NAMESPACE}"; then
      REFLECTED_READY=true
      break
    fi
    if [[ ${attempt} -eq 6 ]]; then
      echo "  Copies from an earlier certificate source are in the way -- replacing them..."
      for ns in "${ARGOCD_NAMESPACE}" "${APP_NAMESPACE}"; do
        if ! reflected_from_source "${ns}"; then
          kubectl delete secret "${TLS_NAME}" -n "${ns}" --ignore-not-found >/dev/null 2>&1 || true
        fi
      done
      kubectl rollout restart deployment/reflector -n kube-system >/dev/null 2>&1 || true
    fi
    sleep 10
  done

  if [[ "${REFLECTED_READY}" == "true" ]]; then
    CURRENT_SECRET_NAME=$(kubectl get ingress argocd-server -n "${ARGOCD_NAMESPACE}" -o jsonpath='{.spec.tls[0].secretName}' 2>/dev/null || true)
    if [[ -n "${CURRENT_SECRET_NAME}" && "${CURRENT_SECRET_NAME}" != "${TLS_NAME}" ]]; then
      echo "⚠ ArgoCD Ingress TLS secretName drifted (\"${CURRENT_SECRET_NAME}\" != \"${TLS_NAME}\") -- correcting..."
      kubectl patch ingress argocd-server -n "${ARGOCD_NAMESPACE}" --type=json \
        -p="[{\"op\":\"replace\",\"path\":\"/spec/tls/0/secretName\",\"value\":\"${TLS_NAME}\"}]"
      echo "✓ ArgoCD Ingress now points at ${TLS_NAME}."
    fi
  else
    echo "⚠ The certificate's copies in ${ARGOCD_NAMESPACE} and ${APP_NAMESPACE} still don't come from ${TLS_NAMESPACE}/${TLS_NAME}"
    echo "  -- ArgoCD and the app will show certificate errors until they do."
    echo "  Check: kubectl get pods -n kube-system -l app.kubernetes.io/name=reflector"
  fi
fi

echo
echo "✓ Deploy complete for env=${ENV}."
echo "Your own az login and ~/.kube/config weren't touched. To use kubectl on this cluster:"
echo "  az aks get-credentials --resource-group ${RESOURCE_GROUP_NAME} --name ${AKS_CLUSTER_NAME}"
echo "Generated credentials are saved at: ${SECRETS_FILE} — copy into your password manager, then delete the file."
