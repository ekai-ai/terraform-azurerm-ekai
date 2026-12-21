#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# self-deploy-destroy.sh  —  tear down what self-deploy.sh created
#
# Usage:  ./scripts/self-deploy-destroy.sh <ENV>
#
# Destroys in reverse order:
#   1. examples/self-deploy/cicd first: its providers need the cluster and
#      ArgoCD still running.
#   2. examples/self-deploy/root, retried once (Postgres/subnet delegation
#      teardown isn't always clean first time), then the grants self-deploy.sh
#      made outside the resource group.
#   3. optional: the resource group (only one self-deploy.sh created, or one
#      holding nothing but the state account), else just the state account.
#   4. optional: the deployer Service Principal.
#
# Each destructive stage asks first. Safe to re-run if it fails partway.
#
# Requires: az, terraform, jq, dig.
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <ENV>"
  exit 1
fi
ENV="$1"

for bin in az terraform jq dig; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: '$bin' is required but not installed."; exit 1; }
done

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
# shellcheck source=lib/azure.sh
source "${SCRIPT_DIR}/lib/azure.sh"

SETTINGS_RC=0
cfg_file_for "${ENV}" >/dev/null || SETTINGS_RC=$?
[[ ${SETTINGS_RC} -eq 2 ]] && exit 1
if [[ ${SETTINGS_RC} -eq 1 ]]; then
  echo "==> No settings for ${ENV} in env/ -- restoring the copy kept in its state storage account."
  read -rp "env_name it was deployed with [${ENV}]: " RESTORE_ENV_NAME </dev/tty
  cfg_restore "${ENV}" "${RESTORE_ENV_NAME:-${ENV}}" || exit 1
  echo "✓ Restored $(basename "${CFG_FILE}") and the backend files."
  echo
fi

cfg_load "${ENV}"
SUBSCRIPTION_ID=$(cfg_get subscription_id)
RESOURCE_GROUP_NAME=$(cfg_get resource_group_name)
ENV_NAME=$(cfg_get env_name)
TLS_SOURCE=$(cfg_get tls.source)

if cfg_bool postgres.delete_lock; then
  echo "ERROR: postgres.delete_lock is on for ${ENV}, so its database is locked against deletion."
  echo "  To destroy it anyway: set postgres.delete_lock to false in env/${ENV}'s settings,"
  echo "  run ./scripts/self-deploy.sh ${ENV} to remove the lock, then run this again."
  exit 1
fi

echo "════════════════════════════════════════════════════════════════"
echo " Ekai Azure self-deploy DESTROY — environment: ${ENV} (resource group: ${RESOURCE_GROUP_NAME})"
echo "════════════════════════════════════════════════════════════════"
echo
if [[ -n "$(cfg_get network.vnet_id)" ]]; then
  echo "This will permanently destroy the AKS cluster, PostgreSQL server, Key Vault,"
  if network_creates_subnets; then
    echo "ArgoCD, DNS zone and the two subnets created for '${ENV}' (the rest of your"
    echo "VNet stays). This cannot be undone."
  else
    echo "ArgoCD, and DNS zone for '${ENV}' (your own VNet stays). This cannot be undone."
  fi
else
  echo "This will permanently destroy the VNet, AKS cluster, PostgreSQL server,"
  echo "Key Vault, ArgoCD, and DNS zone for '${ENV}'. This cannot be undone."
fi
echo
read -rp "Type the environment name (${ENV}) to confirm: " CONFIRM_ENV </dev/tty
if [[ "${CONFIRM_ENV}" != "${ENV}" ]]; then
  echo "Did not match — aborted. Nothing was touched."
  exit 1
fi

az account set --subscription "${SUBSCRIPTION_ID}"

# Prefer the deployer SP's saved credentials so the destroy sees exactly what
# the apply saw; otherwise the current az login.
SP_NAME="ekai-terraform-${ENV}"
OUT_DIR="${REPO_ROOT}/.self-deploy"
SECRETS_FILE="${OUT_DIR}/${ENV}-generated-secrets.txt"

if [[ -f "${SECRETS_FILE}" ]] && grep -q '^ARM_CLIENT_ID=' "${SECRETS_FILE}" 2>/dev/null; then
  echo "==> Reusing the deployer credentials saved by self-deploy.sh (${SECRETS_FILE})."
  ARM_CLIENT_ID=$(grep '^ARM_CLIENT_ID=' "${SECRETS_FILE}" | cut -d= -f2-)
  ARM_CLIENT_SECRET=$(grep '^ARM_CLIENT_SECRET=' "${SECRETS_FILE}" | cut -d= -f2-)
  ARM_TENANT_ID=$(grep '^ARM_TENANT_ID=' "${SECRETS_FILE}" | cut -d= -f2-)
  ARM_SUBSCRIPTION_ID=$(grep '^ARM_SUBSCRIPTION_ID=' "${SECRETS_FILE}" | cut -d= -f2-)
  export ARM_CLIENT_ID ARM_CLIENT_SECRET ARM_TENANT_ID ARM_SUBSCRIPTION_ID
else
  echo "==> No saved deployer credentials at ${SECRETS_FILE} -- using the currently"
  echo "    logged-in az identity instead (must have Owner on ${RESOURCE_GROUP_NAME})."
  # Terraform's backend then reads the state as you.
  ensure_state_access "ekaiterraform${ENV_NAME}" "${RESOURCE_GROUP_NAME}" || exit 1
fi

# use_azuread_auth needs a data role on the state account, which installs
# from an older self-deploy.sh never granted.
if [[ -n "${ARM_CLIENT_ID:-}" ]]; then
  STATE_SP_OBJECT_ID=$(az ad sp show --id "${ARM_CLIENT_ID}" --query id -o tsv 2>/dev/null || true)
  STATE_STORAGE_ACCOUNT_ID=$(az storage account show --name "ekaiterraform$(cfg_get env_name)" --resource-group "${RESOURCE_GROUP_NAME}" --query id -o tsv 2>/dev/null || true)
  if [[ -n "${STATE_SP_OBJECT_ID}" && -n "${STATE_STORAGE_ACCOUNT_ID}" ]]; then
    az role assignment create --assignee-object-id "${STATE_SP_OBJECT_ID}" --assignee-principal-type ServicePrincipal \
      --role "Storage Blob Data Contributor" --scope "${STATE_STORAGE_ACCOUNT_ID}" >/dev/null 2>&1 || true
  fi
fi

# A just-granted role can take minutes to apply.
terraform_init() {
  local attempt
  for attempt in $(seq 1 12); do
    terraform init -upgrade -reconfigure -backend-config="$1" 1>/dev/null && return 0
    echo "  terraform init failed (attempt ${attempt}/12) -- retrying in 15s..."
    sleep 15
  done
  return 1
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
echo "════════ terraform destroy (cicd) ════════"
cd "${REPO_ROOT}/examples/self-deploy/cicd"
terraform_init "../../../env/backend-${ENV}-cicd.tfbackend"
migrate_kubectl_provider
terraform destroy -auto-approve -compact-warnings -var-file="${CFG_FILE}"

echo
echo "✓ cicd destroyed for env=${ENV}."

echo
echo "════════ terraform destroy (bootstrap + cluster + platform) ════════"
cd "${REPO_ROOT}/examples/self-deploy/root"
terraform_init "../../../env/backend-${ENV}.tfbackend"
migrate_kubectl_provider
if ! terraform destroy -auto-approve -compact-warnings -var-file="${CFG_FILE}"; then
  echo "First destroy attempt failed — waiting 60s then retrying once..."
  sleep 60
  terraform refresh -compact-warnings -var-file="${CFG_FILE}" 2>/dev/null || true
  terraform destroy -auto-approve -compact-warnings -var-file="${CFG_FILE}"
fi

echo
echo "✓ Terraform infrastructure destroyed for env=${ENV}."

# Grants outside the resource group go too, as your own login.
# Exact name: --display-name alone matches by prefix.
SP_OBJECT_ID=$(az ad sp list --display-name "${SP_NAME}" --query "[?displayName=='${SP_NAME}'] | [0].id" -o tsv 2>/dev/null || echo "")

if [[ "${TLS_SOURCE}" == "key_vault" && -n "${SP_OBJECT_ID}" ]]; then
  TLS_KV_SCOPE="$(cfg_get tls.key_vault_id)/secrets/$(cfg_get tls.key_vault_certificate_name)"
  echo
  if remove_role "${SP_OBJECT_ID}" "Role Based Access Control Administrator" "${TLS_KV_SCOPE}"; then
    echo "✓ Removed ${SP_NAME}'s access on your Key Vault certificate."
  else
    echo "⚠ Couldn't remove ${SP_NAME}'s access on your Key Vault certificate. As an admin of that vault, run:"
    echo "    az role assignment delete --assignee ${SP_OBJECT_ID} --role \"Role Based Access Control Administrator\" --scope \"${TLS_KV_SCOPE}\""
  fi
fi

VNET_ID=$(cfg_get network.vnet_id)
VNET_RG=$(cut -d/ -f5 <<<"${VNET_ID}")
if [[ -n "${VNET_ID}" && -n "${SP_OBJECT_ID}" && "$(azure_name_key "${VNET_RG}")" != "$(azure_name_key "${RESOURCE_GROUP_NAME}")" ]]; then
  # Where self-deploy.sh put RBAC Administrator: the VNet when Terraform
  # created the subnets.
  AKS_SUBNET_ID=$(cfg_get network.aks_subnet_id)
  network_creates_subnets && AKS_SUBNET_ID="${VNET_ID}"
  NETWORK_ROLE_NAME=$(network_join_role_name "${ENV_NAME}")
  NETWORK_ROLE_SCOPE="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${VNET_RG}"
  echo
  # A custom role can only be deleted once nothing is assigned it.
  if remove_role "${SP_OBJECT_ID}" "Role Based Access Control Administrator" "${AKS_SUBNET_ID}" \
    && remove_role "${SP_OBJECT_ID}" "${NETWORK_ROLE_NAME}" "${VNET_ID}" \
    && az role definition delete --name "${NETWORK_ROLE_NAME}" --scope "${NETWORK_ROLE_SCOPE}" >/dev/null 2>&1; then
    echo "✓ Removed ${SP_NAME}'s access to your VNet ${VNET_ID##*/}, and the '${NETWORK_ROLE_NAME}' role."
  else
    echo "⚠ Couldn't remove ${SP_NAME}'s access to your VNet ${VNET_ID##*/}. As an admin of ${VNET_RG}, run:"
    echo "    az role assignment delete --assignee ${SP_OBJECT_ID} --role \"Role Based Access Control Administrator\" --scope \"${AKS_SUBNET_ID}\""
    echo "    az role assignment delete --assignee ${SP_OBJECT_ID} --role \"${NETWORK_ROLE_NAME}\" --scope \"${VNET_ID}\""
    echo "    az role definition delete --name \"${NETWORK_ROLE_NAME}\" --scope \"${NETWORK_ROLE_SCOPE}\""
  fi
fi

# Removed by scope, so a failed sweep below doesn't leave it.
PG_DNS_ZONE_ID=$(cfg_get network.postgres_private_dns_zone_id)
PG_DNS_ZONE_SUB=$(cut -d/ -f3 <<<"${PG_DNS_ZONE_ID}")
[[ "$(azure_name_key "${PG_DNS_ZONE_SUB}")" == "$(azure_name_key "${SUBSCRIPTION_ID}")" ]] && PG_DNS_ZONE_SUB=""
if [[ -n "${PG_DNS_ZONE_ID}" && -n "${SP_OBJECT_ID}" && "$(azure_name_key "$(cut -d/ -f3,5 <<<"${PG_DNS_ZONE_ID}")")" != "$(azure_name_key "${SUBSCRIPTION_ID}/${RESOURCE_GROUP_NAME}")" ]]; then
  echo
  if remove_role "${SP_OBJECT_ID}" "Private DNS Zone Contributor" "${PG_DNS_ZONE_ID}"; then
    echo "✓ Removed ${SP_NAME}'s access to your private DNS zone ${PG_DNS_ZONE_ID##*/}."
  else
    echo "⚠ Couldn't remove ${SP_NAME}'s access to your private DNS zone ${PG_DNS_ZONE_ID##*/}. As an admin of that zone, run:"
    echo "    az role assignment delete --assignee ${SP_OBJECT_ID} --role \"Private DNS Zone Contributor\" --scope \"${PG_DNS_ZONE_ID}\""
  fi
fi

# Anything else of the same kinds still assigned to the SP comes from an
# earlier run's settings (another certificate, another VNet or DNS zone; DNS
# zones also in the current zone's subscription).
if [[ -n "${SP_OBJECT_ID}" ]]; then
  if ! sweep_grants "${SP_OBJECT_ID}" "$(network_join_role_name "${ENV_NAME}")" "$(if cfg_bool shared_resource_group; then echo "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP_NAME}"; fi)" "" "" "${PG_DNS_ZONE_SUB}"; then
    echo "⚠ Couldn't check ${SP_NAME} for grants left from earlier runs."
  fi
fi

# Removed before the SP might be: a deleted SP's assignments would keep the
# role from being deleted, and a role definition outlives its group.
DEPLOYER_ROLE_NAME=$(deployer_role_name "${ENV_NAME}")
RG_ID="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP_NAME}"
if [[ -n "${SP_OBJECT_ID}" && -n "$(az role definition list --name "${DEPLOYER_ROLE_NAME}" --scope "${RG_ID}" --query '[0].name' -o tsv 2>/dev/null)" ]]; then
  echo
  if remove_role "${SP_OBJECT_ID}" "Role Based Access Control Administrator" "${RG_ID}" \
    && remove_role "${SP_OBJECT_ID}" "${DEPLOYER_ROLE_NAME}" "${RG_ID}" \
    && az role definition delete --name "${DEPLOYER_ROLE_NAME}" --scope "${RG_ID}" >/dev/null 2>&1; then
    echo "✓ Removed ${SP_NAME}'s role on ${RESOURCE_GROUP_NAME}, and the '${DEPLOYER_ROLE_NAME}' role."
  else
    echo "⚠ Couldn't remove ${SP_NAME}'s role on ${RESOURCE_GROUP_NAME}. As an admin of that group, run:"
    echo "    az role assignment delete --assignee ${SP_OBJECT_ID} --role \"Role Based Access Control Administrator\" --scope \"${RG_ID}\""
    echo "    az role assignment delete --assignee ${SP_OBJECT_ID} --role \"${DEPLOYER_ROLE_NAME}\" --scope \"${RG_ID}\""
    echo "    az role definition delete --name \"${DEPLOYER_ROLE_NAME}\" --scope \"${RG_ID}\""
  fi
fi

# The whole group is only offered when nothing of anyone else's depends on it.
STATE_STORAGE_ACCOUNT="ekaiterraform$(cfg_get env_name)"
CLEAN_RG=""
RG_ASKED=false
OFFER_STATE_ONLY=false
echo
if [[ "$(az group exists --name "${RESOURCE_GROUP_NAME}" -o tsv 2>/dev/null || true)" != "true" ]]; then
  echo "Resource group ${RESOURCE_GROUP_NAME} is already gone."
elif ! LEFT_OVER=$(az resource list --resource-group "${RESOURCE_GROUP_NAME}" --query "[?name!='${STATE_STORAGE_ACCOUNT}'].{name: name, type: type}" -o json 2>/dev/null); then
  echo "⚠ Couldn't list what's left in ${RESOURCE_GROUP_NAME}, so it's left as it is."
else
  LEFT_NAMES=$(jq -r '[.[].name] | if length > 8 then (.[:8] + ["and \(length - 8) more"]) else . end | join(", ")' <<<"${LEFT_OVER}")
  OTHER_ENVS=$(jq -r '[.[] | select(.type == "Microsoft.Storage/storageAccounts" and (.name | startswith("ekaiterraform"))) | .name] | join(", ")' <<<"${LEFT_OVER}")
  RG_TAG=$(az group show --name "${RESOURCE_GROUP_NAME}" --query "tags.\"${EKAI_MANAGED_TAG}\"" -o tsv 2>/dev/null || true)
  if cfg_bool shared_resource_group; then
    echo "${RESOURCE_GROUP_NAME} is shared with other resources (shared_resource_group = true), so it stays."
    OFFER_STATE_ONLY=true
  elif [[ -n "${OTHER_ENVS}" ]]; then
    echo "${RESOURCE_GROUP_NAME} still holds another Ekai env's Terraform state (${OTHER_ENVS}), so it stays."
    OFFER_STATE_ONLY=true
  elif [[ "${RG_TAG}" == "$(cfg_get env_name)" ]]; then
    RG_LEFT=""
    if [[ -n "${LEFT_NAMES}" ]]; then
      RG_LEFT=", and what is still in it: ${LEFT_NAMES}"
    fi
    RG_ASKED=true
    read -rp "Also delete the resource group ${RESOURCE_GROUP_NAME} (tfstate storage account included${RG_LEFT})? [y/N] " CLEAN_RG </dev/tty
  elif [[ -z "${LEFT_NAMES}" ]]; then
    RG_ASKED=true
    read -rp "Also delete the resource group ${RESOURCE_GROUP_NAME}? It isn't tagged as created by self-deploy.sh for this env, but nothing except the tfstate storage account is left in it. [y/N] " CLEAN_RG </dev/tty
  else
    echo "${RESOURCE_GROUP_NAME} wasn't created for this env and still holds other resources (${LEFT_NAMES}), so it stays."
    OFFER_STATE_ONLY=true
  fi
fi
if [[ "${OFFER_STATE_ONLY}" == "true" ]]; then
  read -rp "Delete just the tfstate storage account ${STATE_STORAGE_ACCOUNT}? [y/N] " CLEAN_SA </dev/tty
  if [[ "${CLEAN_SA}" =~ ^[Yy]$ ]]; then
    az storage account delete --name "${STATE_STORAGE_ACCOUNT}" --resource-group "${RESOURCE_GROUP_NAME}" --yes
    echo "  ✓ Deleted ${STATE_STORAGE_ACCOUNT}."
  else
    echo "Skipped — the env name (${ENV}) is not reusable until it's deleted."
  fi
fi
if [[ "${CLEAN_RG}" =~ ^[Yy]$ ]]; then
  echo "==> Deleting ${RESOURCE_GROUP_NAME}..."
  az group delete --name "${RESOURCE_GROUP_NAME}" --yes --no-wait
  # A redeploy against a group still mid-delete fails or silently no-ops.
  echo "  Waiting for deletion to finish (can take several minutes for a full AKS + networking + Postgres env)..."
  # The SP's Owner is scoped to this group, so mid-delete it gets
  # AuthorizationFailed: that means the deletion is progressing.
  DELETED=false
  for _ in $(seq 1 60); do
    # || true: AuthorizationFailed exits non-zero, which set -e would end on.
    # -o tsv: the user's own az output format (e.g. table) would never read
    # "false".
    EXISTS_OUTPUT=$(az group exists --name "${RESOURCE_GROUP_NAME}" -o tsv 2>&1) || true
    if [[ "${EXISTS_OUTPUT}" == "false" ]]; then
      echo "  ✓ ${RESOURCE_GROUP_NAME} deleted."
      DELETED=true
      break
    elif echo "${EXISTS_OUTPUT}" | grep -qi "AuthorizationFailed"; then
      echo "  ✓ Lost visibility into ${RESOURCE_GROUP_NAME} -- its own RBAC scope is"
      echo "    being torn down as part of the deletion, which confirms it's actively"
      echo "    progressing (not stuck). Stopping polling here; Azure finishes the"
      echo "    rest in the background regardless of this script watching it."
      DELETED=true
      break
    fi
    sleep 15
  done
  if [[ "${DELETED}" != "true" ]]; then
    echo "  ⚠ Still deleting after 15 minutes -- Azure is still processing it in the"
    echo "    background. Check status: az group show --name ${RESOURCE_GROUP_NAME}"
    echo "    (run that as your own admin account, not the scoped deployer SP, which"
    echo "    may have already lost visibility into this RG per above)."
    echo "    Wait for it to finish before re-running self-deploy.sh with this env name."
  fi
elif [[ "${RG_ASKED}" == "true" ]]; then
  echo "Skipped — the env name (${ENV}) is not reusable until this is run, since the state storage account still exists."
fi

echo
read -rp "Also delete the deployer service principal ${SP_NAME}? [y/N] " CLEAN_SP </dev/tty
if [[ "${CLEAN_SP}" =~ ^[Yy]$ ]]; then
  # Deleting an Entra object needs an Entra role, which a deployer SP login
  # never has: it would fail with a bare "Insufficient privileges".
  CURRENT_ACCOUNT_TYPE=$(az account show --query user.type -o tsv 2>/dev/null || echo "")
  if [[ "${CURRENT_ACCOUNT_TYPE}" == "servicePrincipal" ]]; then
    echo "  ⚠ az is currently authenticated as a service principal -- it can't delete"
    echo "    Entra app registrations (needs an Entra role, e.g. Application"
    echo "    Administrator, which a scoped deployer SP never has)."
    echo "    Run 'az login' with your admin account, then remove it with:"
    echo "      az ad sp delete --id \$(az ad sp list --display-name ${SP_NAME} --query \"[?displayName=='${SP_NAME}'] | [0].appId\" -o tsv)"
    echo "    (leaving ${SECRETS_FILE} in place until then)"
  else
    # Exact name: --display-name alone matches by prefix.
    SP_ID=$(az ad sp list --display-name "${SP_NAME}" --query "[?displayName=='${SP_NAME}'] | [0].appId" -o tsv 2>/dev/null || echo "")
    if [[ -n "${SP_ID}" && "${SP_ID}" != "null" ]]; then
      az ad sp delete --id "${SP_ID}"
      echo "  Removed ${SP_NAME}."
    else
      echo "  ${SP_NAME} not found — already removed?"
    fi
    rm -f "${SECRETS_FILE}"
  fi
else
  echo "Skipped."
fi

echo
echo "✓ Done."
