#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# self-deploy.sh  —  Azure self-deployment, made easy
#
# Usage:  ./scripts/self-deploy.sh <ENV>
#   ENV   environment name — must have matching settings in
#         env/<ENV>.tfvars.json or env/<ENV>.tfvars (e.g. customer)
#
# What it does, in plain terms:
#   0. Checks the settings and, for a certificate you bring yourself, the
#      certificate (scripts/preflight.sh) -- before anything is created
#   1. Registers the Azure resource providers Terraform needs (under YOUR
#      already-authenticated `az login` identity — this script needs
#      subscription-level rights throughout)
#   2. Creates the resource group everything in this env lives in, tagged
#      ekai-managed=<env_name> (or uses yours: empty, or shared with other
#      resources when shared_resource_group = true)
#   3. Creates a scoped deployer Service Principal (not your own admin
#      identity) with just the roles Terraform needs -- "Owner" scoped to
#      that one resource group (in a shared group, a role limited to the
#      resource types Ekai creates instead), plus a client secret for it. Only when
#      purge_vault_on_destroy = true in the target env's tfvars (internal
#      fast destroy/reapply test loops, never the customer default) does it
#      also grant a minimal subscription-scoped custom role for purging a
#      soft-deleted Key Vault. No Entra ID directory role is needed at all --
#      ESO's workload identity is a plain user-assigned managed identity
#      (modules/key_vault), not an Entra app registration. With
#      tls.source = "key_vault" it also lets the deployer SP grant ESO read
#      access to that one certificate in your vault, and with your own VNet
#      in another resource group (network.vnet_id), read and join that VNet
#      and grant AKS Network Contributor on its subnet, and with your own
#      private DNS zone for PostgreSQL (network.postgres_private_dns_zone_id),
#      Private DNS Zone Contributor on that zone (see PERMISSIONS.md).
#   4. Initializes the Terraform state backend (storage account + container)
#   5. Optionally runs the actual Terraform deploy — 2 applies (repo root,
#      then cicd/; down from the original 4 separate layers, but not all the
#      way to 1 — see cicd/main.tf's file header for why), after one clear
#      confirmation, since that step creates real cloud resources and costs
#      money
#
# cicd_provider = "none" (self-service, e.g. env/customer.tfvars) generates
# its own DB/Redis/ArgoCD credentials and the app's secret directly in
# Terraform — no master Key Vault secret to pre-seed, no password prompts
# here.
#
# Requires: az (authenticated with subscription-level rights -- no Entra ID
#           directory role needed, only Azure RBAC), kubectl, jq, dig,
#           terraform, openssl.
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
# Exits with Terraform's own message if a setting is missing or invalid
# (placeholder subscription ID, dns_zone that isn't a domain, acme_email
# missing for Let's Encrypt, incomplete tls settings, ...).
cfg_load "${ENV}"

echo "════════════════════════════════════════════════════════════════"
echo " Ekai Azure self-deploy — environment: ${ENV}"
echo "════════════════════════════════════════════════════════════════"
echo

SUBSCRIPTION_ID=$(cfg_get subscription_id)
REGION=$(cfg_get region)
RESOURCE_GROUP_NAME=$(cfg_get resource_group_name)
# The custom roles are named after env_name, not the settings file: role
# names are unique across the whole Entra tenant, and env_name is already
# unique enough to name the env's global state storage account.
ENV_NAME=$(cfg_get env_name)
DNS_ZONE=$(cfg_get dns_zone)
TLS_SOURCE=$(cfg_get tls.source)

az account set --subscription "${SUBSCRIPTION_ID}"

# Captured before anything switches it -- restored at the end, same
# reasoning as AWS/GCP's scripts: a second run of this script shouldn't
# start already authenticated as last run's narrowly-scoped deployer SP.
ORIGINAL_ACCOUNT=$(az account show --query user.name -o tsv 2>/dev/null || echo "")
ORIGINAL_ACCOUNT_TYPE=$(az account show --query user.type -o tsv 2>/dev/null || echo "")

# Fail fast here instead of deep into Step 3 with a confusing "Insufficient
# privileges" on `az ad sp create-for-rbac`/`credential reset`. Older
# versions of this script left the local az CLI logged in as the env's
# scoped deployer SP (Owner on just its one resource group, nothing in Entra
# ID); this one keeps that login in a throwaway config directory, but a CLI
# still in that state from an older run lands here. A human admin login
# always shows user.type "user".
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

# Read-only. Stops here, before anything is created, if the certificate you
# brought can't work (wrong key, expired, doesn't cover the hostnames, ...).
"${SCRIPT_DIR}/preflight.sh" "${ENV}"
echo

OUT_DIR="${REPO_ROOT}/.self-deploy"
mkdir -p "${OUT_DIR}"
SECRETS_FILE="${OUT_DIR}/${ENV}-generated-secrets.txt"
: > "${SECRETS_FILE}"
chmod 600 "${SECRETS_FILE}"
echo "# Generated by self-deploy.sh for env=${ENV} — copy into your password manager, then delete this file" >> "${SECRETS_FILE}"

# ── Step 1 — Register required Azure resource providers ──────────────────────
# Equivalent of GCP's `gcloud services enable`. Most subscriptions already
# have these auto-registered from prior use, but a brand-new subscription
# (exactly what self-service onboards) can have some or all of them
# unregistered, which fails `terraform apply` deep into the run with an
# opaque "MissingSubscriptionRegistration" error instead of failing fast
# here with a clear one.
echo "──── Step 1/5: Register Azure resource providers ───────────────────"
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
# A group this script creates is tagged ekai-managed=<env_name>: the only
# kind self-deploy-destroy.sh offers to delete whole, even with something
# else left in it. An existing group's tags are never touched. preflight.sh has
# already stopped if the group holds other resources and
# shared_resource_group isn't set.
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

# Owner (not Contributor) scoped to just this one resource group: Terraform
# itself creates azurerm_role_assignment resources throughout this repo (Key
# Vault RBAC, ACR AcrPull, DNS Zone Contributor, the shared app identity's
# Key Vault role, ...) -- Contributor alone cannot create or modify role
# assignments in Azure RBAC, only "User Access Administrator"/"Owner" can.
# Scoping Owner to one resource group (not the subscription) keeps the blast
# radius contained to this one deployment, same spirit as AWS/GCP's scoped
# deployer identities even though Azure's RBAC role catalog doesn't offer an
# equivalently narrow predefined role for "can create role assignments."
#
# shared_resource_group = true: the group holds other things too, so instead
# of Owner the SP gets a custom role limited to the resource types the root
# apply creates, and Role Based Access Control Administrator limited to the
# roles Terraform assigns (see lib/azure.sh for both, and why the SP can
# still change other resources of those types). Owner from an earlier run
# without the setting is removed, and the other way round.
#
# Captured once here, reused below for the Key Vault purge role grant when
# purge_vault_on_destroy = true.
SP_OBJECT_ID=$(az ad sp show --id "${APP_ID}" --query id -o tsv)
DEPLOYER_ROLE_NAME=$(deployer_role_name "${ENV_NAME}")

if cfg_bool shared_resource_group; then
  DEPLOYER_ROLE_FILE="${OUT_DIR}/${ENV}-deployer-role.json"
  custom_role_json "${DEPLOYER_ROLE_NAME}" "${RG_ID}" \
    "Manage the resource types an Ekai install creates, in one resource group shared with other things." \
    "${DEPLOYER_ROLE_ACTIONS}" >"${DEPLOYER_ROLE_FILE}"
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
  # The custom role is only there if an earlier run had
  # shared_resource_group = true. Settings rebuilt by recover-tfvars.sh
  # can't know that, so widening to Owner on what may still be a shared
  # group takes an explicit yes.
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

# tls.source = "key_vault": Terraform (running as the deployer SP) grants
# ESO's managed identity "Key Vault Secrets User" on the client's
# certificate. The deployer SP has no rights in the client's vault, so it
# gets "Role Based Access Control Administrator" on that one certificate,
# with a condition that lets it assign and remove "Key Vault Secrets User"
# and nothing else. Granted here, as the admin running this script, because
# ESO's identity only exists once Terraform has created it.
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

# network.vnet_id in another resource group: Terraform (as the deployer SP)
# reads your VNet and its two subnets, puts the AKS nodes and the PostgreSQL
# server in them, links the database's private DNS zone to the VNet, and
# gives AKS's own identity Network Contributor on the AKS subnet. The SP has
# no rights there, so it gets a custom role with just those reads and joins
# on the VNet -- nothing that changes or deletes anything in it -- and "Role
# Based Access Control Administrator" on the AKS subnet, with a condition that
# lets it assign and remove Network Contributor and nothing else. A VNet in
# this env's own resource group is covered by the SP's role there.
VNET_ID=$(cfg_get network.vnet_id)
if [[ -n "${VNET_ID}" ]]; then
  VNET_RG=$(cut -d/ -f5 <<<"${VNET_ID}")
  if [[ "$(azure_name_key "${VNET_RG}")" == "$(azure_name_key "${RESOURCE_GROUP_NAME}")" ]]; then
    echo "==> network.vnet_id is in ${RESOURCE_GROUP_NAME} -- ${SP_NAME}'s role there covers it."
  else
    AKS_SUBNET_ID=$(cfg_get network.aks_subnet_id)
    NETWORK_ROLE_NAME=$(network_join_role_name "${ENV_NAME}")
    NETWORK_ROLE_FILE="${OUT_DIR}/${ENV}-network-join-role.json"
    SUBNET_RBAC_CONDITION=$(rbac_admin_condition "${NETWORK_CONTRIBUTOR_ROLE_ID}")
    custom_role_json "${NETWORK_ROLE_NAME}" "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${VNET_RG}" \
      "Read and join one VNet: lets the ekai deployer put AKS and PostgreSQL in its subnets and link a private DNS zone to it. Nothing that changes or deletes anything." \
      "${NETWORK_JOIN_ROLE_ACTIONS}" >"${NETWORK_ROLE_FILE}"

    echo "==> network.vnet_id -- letting ${SP_NAME} use your VNet ${VNET_ID##*/}..."
    ROLE_ERR=""
    if ROLE_ERR=$(ensure_custom_role "${NETWORK_ROLE_FILE}" 2>&1) \
      && assign_role "${SP_OBJECT_ID}" "${NETWORK_ROLE_NAME}" "${VNET_ID}" \
      && assign_role "${SP_OBJECT_ID}" "Role Based Access Control Administrator" "${AKS_SUBNET_ID}" "${SUBNET_RBAC_CONDITION}"; then
      rm -f "${NETWORK_ROLE_FILE}"
      echo "✓ ${SP_NAME} can read and join ${VNET_ID##*/} and grant AKS Network Contributor on ${AKS_SUBNET_ID##*/}, nothing else there."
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

# network.postgres_private_dns_zone_id: the PostgreSQL server's address goes
# in your own private DNS zone, which Azure only does when whoever creates or
# updates the server can manage that zone. The deployer SP gets Private DNS
# Zone Contributor on that one zone. A zone in this env's own resource group
# is covered by the SP's role there.
PG_DNS_ZONE_ID=$(cfg_get network.postgres_private_dns_zone_id)
PG_DNS_ZONE_SCOPE=""
if [[ -n "${PG_DNS_ZONE_ID}" ]]; then
  if [[ "$(azure_name_key "$(cut -d/ -f3,5 <<<"${PG_DNS_ZONE_ID}")")" == "$(azure_name_key "${SUBSCRIPTION_ID}/${RESOURCE_GROUP_NAME}")" ]]; then
    echo "==> network.postgres_private_dns_zone_id is in ${RESOURCE_GROUP_NAME} -- ${SP_NAME}'s role there covers it."
  else
    PG_DNS_ZONE_SCOPE="${PG_DNS_ZONE_ID}"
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

# Grants an earlier run made for settings that have changed since (another
# certificate source, another VNet, a group no longer shared) would otherwise
# outlive their use: a leftover one on a Key Vault certificate still lets the
# SP give itself read access to that certificate's private key. They're
# swept only after the root apply: until then Terraform may still need them
# to remove what it assigned with them (ESO's access to the old certificate,
# AKS's on the old subnet).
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

# Key Vault purge role -- only when purge_vault_on_destroy = true in this
# env's tfvars (internal fast destroy/reapply test loops; see variables.tf's
# description of that variable). Left unset/false, this whole block is
# skipped -- the expected, default customer path, and it asks for nothing
# beyond the resource-group "Owner" grant above.
#
# Why this needs its own role instead of just being covered by "Owner" on
# the resource group: Microsoft.KeyVault/locations/deletedVaults is a
# region-level collection, not a resource-group-scoped one -- its ARM ID
# (/subscriptions/<sub>/providers/Microsoft.KeyVault/locations/<region>/
# deletedVaults/<name>) has no resource-group segment anywhere in it, so
# "purge" can only ever be granted at subscription scope or higher, never
# narrower. Rather than hand the deployer SP subscription-level "Owner" (or
# any built-in role broad enough to cover this), we create the narrowest
# possible custom role -- just the two Actions below, nothing else -- and
# grant only that at subscription scope. This role only needs to exist once
# per subscription, not once per env, so creating it is idempotent across
# repeated runs.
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

# ── Step 3 — State backend ────────────────────────────────────────────────────
echo "──── Step 4/5: State backend ───────────────────────────────────────"
"${SCRIPT_DIR}/init-state-backend.sh" "${ENV}"

# Terraform reads and writes state with Azure AD (use_azuread_auth in the
# backend files), which takes a data role -- Owner on the resource group
# doesn't include one.
STATE_STORAGE_ACCOUNT_ID=$(az storage account show --name "${STATE_STORAGE_ACCOUNT}" --resource-group "${RESOURCE_GROUP_NAME}" --query id -o tsv)
if ! assign_role "${SP_OBJECT_ID}" "Storage Blob Data Contributor" "${STATE_STORAGE_ACCOUNT_ID}"; then
  echo "ERROR: failed to grant Storage Blob Data Contributor on ${STATE_STORAGE_ACCOUNT} to ${SP_NAME} after 5 attempts."
  exit 1
fi
echo "✓ ${SP_NAME} can read and write the Terraform state."
echo

# ── Step 4 — Deploy (optional) ────────────────────────────────────────────────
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

# The deployer SP's az login goes into a throwaway config directory, and the
# cluster's kubeconfig into a throwaway file, so your own `az login` and
# ~/.kube/config stay exactly as they were. Both are removed on every exit
# path (success, error, Ctrl-C).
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

# The state storage role granted in Step 4 can take a few minutes to apply,
# and terraform init fails with a 403 until it has.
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

# 2 applies, in order: bootstrap+cluster+platform first (its state feeds
# cicd's terraform_remote_state read — see cicd/main.tf's file header for why
# cicd can't be folded into this same apply), then cicd. Both run from
# examples/self-deploy/{root,cicd} — the repo root and cicd/ directories are
# pure Terraform modules now (no backend block of their own; see
# providers.tf / cicd/providers.tf), so they can't be applied directly.
# One-time upgrade for installs that predate MinIO's removal. The self-service
# app secret is created once and never overwritten (lifecycle.ignore_changes in
# modules/platform), so those installs still have USE_MINIO=true plus MINIO_*
# and EKAI_BUCKET pointing at a service that no longer exists. A no-op on fresh
# installs and once USE_MINIO is "false". Warns instead of failing the deploy:
# file storage is unavailable either way.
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
  # A new secret version starts with no tags, which would show up as a tags
  # diff on the next plan -- carry them over (positional params as the array:
  # bash 3.2 on macOS has no mapfile and trips over empty arrays under set -u).
  set --
  while IFS= read -r tag; do set -- "$@" "${tag}"; done < <(jq -r '(.tags // {}) | to_entries[] | "\(.key)=\(.value)"' <<<"${secret_json}")
  if az keyvault secret set --vault-name "${vault}" --name "${name}" --file "${secret_file}" --encoding utf-8 --content-type application/json --tags "$@" >/dev/null; then
    echo "✓ MinIO settings removed."
  else
    echo "⚠ Could not update the ${name} secret. In ${vault}, delete MINIO_ENDPOINT_URL, MINIO_ACCESS_KEY, MINIO_SECRET_ACCESS_KEY and EKAI_BUCKET from it and set USE_MINIO to \"false\"."
  fi
  rm -f "${secret_file}"
}

# Plans to a file, stops if the plan would delete or replace something whose
# data doesn't come back (scripts/lib/plan.sh) -- a settings change can do
# that, and nothing else here asks before applying -- then applies exactly
# that plan. Run from the config directory, after its terraform init.
plan_and_apply() {
  local plan_file="${PLAN_DIR}/$1.tfplan" destructive
  terraform plan -input=false -compact-warnings -var-file="${CFG_FILE}" -out="${plan_file}"
  destructive=$(plan_destructive_changes "${plan_file}")
  if [[ -n "${destructive}" && "${ALLOW_REPLACE}" -ne 1 ]]; then
    echo
    echo "ERROR: this plan would delete or replace things whose data doesn't come back:"
    echo "${destructive}" | sed 's/^/  /'
    echo "  Usually a setting changed that can only be applied by recreating them."
    echo "  Nothing was changed. Undo that setting -- or, if losing that data is"
    echo "  really intended, re-run with --allow-replace."
    exit 1
  fi
  terraform apply -input=false -compact-warnings "${plan_file}"
}

# One-time, idempotent: state written before the kubectl provider moved from
# the unmaintained gavinbunney/kubectl to its maintained alekc/kubectl fork
# still names the old provider. A no-op on already-migrated state. Skipped
# when the state has no resources yet (a new env): state subcommands exit 1
# with "No state file was found!" there, and set -e would end the script.
# Run from the config directory, right after its terraform init.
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
# As your own login, like the grants above: the deployer SP can't remove its
# own role assignments.
if ! (export AZURE_CONFIG_DIR="${ADMIN_AZURE_CONFIG_DIR}" && sweep_grants "${SP_OBJECT_ID}" "$(network_join_role_name "${ENV_NAME}")" "${KEEP_RBAC_SCOPES}" "${KEEP_JOIN_SCOPE}" "${PG_DNS_ZONE_SCOPE}"); then
  echo "⚠ Couldn't check ${SP_NAME} for grants an earlier run made outside ${RESOURCE_GROUP_NAME}; nothing was removed."
fi
remove_legacy_minio_settings "$(terraform output -raw key_vault_name)" "$(terraform output -raw secrets_name)"

# ── DNS delegation — only when Terraform just created a NEW DNS zone.
# Delegating dns_zone to Azure's nameservers at your registrar/parent zone is
# out-of-band and human-timed -- Terraform has no access to do it for you.
# Until it's done, none of the hostnames resolve, and with Let's Encrypt,
# cert-manager's ACME DNS-01 challenge for the wildcard TLS cert can never
# succeed either (Let's Encrypt can't find the zone via public DNS to verify
# the challenge record), even though the apply above still succeeds --
# the Certificate resource just sits at READY=False indefinitely, same
# non-blocking-apply behavior as GCP (unlike AWS's synchronous ACM
# validation, which blocks the apply itself).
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

# ── Wait for the wildcard TLS certificate ────────────────────────────────────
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
    # cert-manager's DNS-01 propagation self-check can get stuck reporting
    # "not yet propagated" indefinitely even once DNS is genuinely fine --
    # same class of stale-cache issue GCP's self-deploy.sh works around.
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
  # file: Terraform wrote the secret itself, so it's already there.
  # key_vault: ESO has to read it from the client's vault first, and the role
  # assignment that lets it can take a few minutes to take effect.
  echo "==> Waiting for your certificate to reach the cluster (${TLS_NAMESPACE}/${TLS_NAME})..."
  for _ in $(seq 1 20); do
    if [[ -n "$(kubectl get secret "${TLS_NAME}" -n "${TLS_NAMESPACE}" -o jsonpath='{.data.tls\.crt}' 2>/dev/null)" ]]; then
      TLS_READY=true
      break
    fi
    sleep 15
  done

  if [[ "${TLS_READY}" == "true" ]]; then
    # The same checks preflight.sh ran on the input, now on what the
    # ingresses will actually serve -- for key_vault, the first chance to
    # check the certificate at all if your account couldn't read the vault.
    # shellcheck source=lib/checks.sh
    source "${SCRIPT_DIR}/lib/checks.sh"
    # shellcheck source=lib/tls.sh
    source "${SCRIPT_DIR}/lib/tls.sh"
    # Inside PLAN_DIR: it gets the private key, and the EXIT trap removes it.
    TLS_CHECK_DIR=$(mktemp -d "${PLAN_DIR}/tls.XXXXXX")
    kubectl get secret "${TLS_NAME}" -n "${TLS_NAMESPACE}" -o jsonpath='{.data.tls\.crt}' | openssl base64 -d -A >"${TLS_CHECK_DIR}/tls.crt"
    kubectl get secret "${TLS_NAME}" -n "${TLS_NAMESPACE}" -o jsonpath='{.data.tls\.key}' | openssl base64 -d -A >"${TLS_CHECK_DIR}/tls.key"
    echo "==> Checking the certificate the ingresses will serve:"
    tls_check_pem "${TLS_CHECK_DIR}/tls.crt" "${TLS_CHECK_DIR}/tls.key" "${DNS_ZONE}" \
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

# ── Confirm the ArgoCD Ingress actually points at the cert ───────────────────
# The source cert being Ready only means cert-manager (or ESO, or Terraform)
# finished -- it says nothing about whether the reflector has mirrored it
# into argocd's namespace yet, or whether the ArgoCD Ingress's
# spec.tls[0].secretName still matches that mirrored secret's name.
# Confirmed live that the two can drift apart (e.g. a manual kubectl edit)
# with no error anywhere -- nginx just silently falls back to its default
# fake cert. Verify the live object, don't just trust the Helm release's
# recorded values.
#
# A copy also has to come from the current source. After a tls.source
# switch, the copies from the old source stay until reflector re-lists
# (hourly): it doesn't copy into a namespace that already holds a copy of
# something else, and once the old source is deleted it deletes those copies
# without making new ones. So copies that still don't point at the current
# source after a minute are deleted and reflector restarted, which copies
# the current source straight away.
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
