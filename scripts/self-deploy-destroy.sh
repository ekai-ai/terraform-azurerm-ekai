#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# self-deploy-destroy.sh  —  tear down what self-deploy.sh created
#
# Usage:  ./scripts/self-deploy-destroy.sh <ENV>
#
# The repo root and cicd/ are reusable Terraform modules (no backend block
# of their own — see providers.tf / cicd/providers.tf); the actual
# state-holding root configs that apply/destroy them live at
# examples/self-deploy/{root,cicd} (down from the original 4 layers, but not
# all the way to 1 — see cicd/main.tf's file header for why the cicd apply
# has to stay separate from root's). Destroy runs in reverse dependency order:
#   1. terraform destroy in examples/self-deploy/cicd FIRST — its
#      kubernetes/kubectl/argocd providers are fed directly from the root
#      config's own outputs (static AKS cert fields + the argocd provider's
#      native port_forward_with_namespace — see cicd/providers.tf), so it
#      needs the root config's cluster/ArgoCD still live to clean up
#      ExternalSecrets/the ArgoCD Application against. Unlike AWS/GCP, no
#      separate `kubectl port-forward` process or `az aks get-credentials`
#      step is needed here — Terraform's own provider config handles both.
#   2. terraform destroy in examples/self-deploy/root (bootstrap+cluster+
#      platform, combined) — Terraform sequences this internally in reverse
#      dependency order (platform, then cluster, then bootstrap — see
#      main.tf's module depends_on chain). One defensive retry: Postgres +
#      VNet subnet delegation teardown timing isn't always fully clean on
#      the first attempt (same genre of race AWS/GCP's own destroy scripts
#      retry around, though Azure's AKS/nginx-ingress/cert-manager stack
#      doesn't have AWS's ALB-specific finalizer/webhook bugs — this repo's
#      ingress/autoscaling architecture is structurally like GCP's, not
#      AWS's, so no ALB-style cleanup helpers are needed here either).
#      Then it removes what self-deploy.sh granted the deployer outside the
#      resource group: on your Key Vault certificate (tls.source =
#      "key_vault") and on your own VNet (network.vnet_id), which stays.
#   3. optional: delete the resource group entirely (cascades to the tfstate
#      storage account + container, and anything else left behind) -- offered
#      only for a group self-deploy.sh created (tagged ekai-managed=<env>) or
#      one with nothing but the state storage account left in it; in any
#      other group, just the state storage account
#   4. optional: delete the deployer Service Principal
#
# Each destructive stage has its own confirmation — say no to any of them and
# the rest still runs. Safe to re-run if it fails partway.
#
# Requires: az, terraform, jq, dig, python3 (the last only if env/<ENV>.tfvars
# needs recovering via recover-tfvars.sh).
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <ENV>"
  exit 1
fi
ENV="$1"

# Checked before the recovery block below, not after -- recover-tfvars.sh
# (which this script may call next) needs python3 on top of this script's
# own az/terraform/jq/dig, so this has to cover both before either runs.
for bin in az terraform jq dig python3; do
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
  TFVARS="${REPO_ROOT}/env/${ENV}.tfvars"
  echo "==> No settings for ${ENV} in env/ -- attempting to recover ${TFVARS} from Terraform state."
  read -rp "Azure region this env was deployed into: " RECOVER_REGION </dev/tty
  if [[ -z "${RECOVER_REGION}" ]]; then
    echo "ERROR: region is required to recover ${TFVARS}."
    exit 1
  fi
  "${SCRIPT_DIR}/recover-tfvars.sh" "${ENV}" "${RECOVER_REGION}"
  if [[ ! -f "${TFVARS}" ]]; then
    echo "ERROR: recovery failed -- ${TFVARS} still doesn't exist."
    exit 1
  fi
  echo
  echo "⚠ Recovered ${TFVARS} from state. Its values weren't verified against a"
  echo "  plan first (see recover-tfvars.sh's own note on why that matters) --"
  echo "  proceeding anyway since this is a destroy, not an apply."
  echo
fi

cfg_load "${ENV}"
SUBSCRIPTION_ID=$(cfg_get subscription_id)
RESOURCE_GROUP_NAME=$(cfg_get resource_group_name)
# self-deploy.sh names its custom roles after env_name (unique in the tenant).
ENV_NAME=$(cfg_get env_name)
TLS_SOURCE=$(cfg_get tls.source)

echo "════════════════════════════════════════════════════════════════"
echo " Ekai Azure self-deploy DESTROY — environment: ${ENV} (resource group: ${RESOURCE_GROUP_NAME})"
echo "════════════════════════════════════════════════════════════════"
echo
if [[ -n "$(cfg_get network.vnet_id)" ]]; then
  echo "This will permanently destroy the AKS cluster, PostgreSQL server, Key Vault,"
  echo "ArgoCD, and DNS zone for '${ENV}' (your own VNet stays). This cannot be undone."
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

# ── Deployer identity — reuse self-deploy.sh's credentials if present, else
# authenticate as whatever `az login` identity is already active (it just
# needs Owner on this one resource group, same as self-deploy.sh granted the
# deployer SP -- if that SP still exists, prefer it so this destroy sees
# exactly what the apply saw). ────────────────────────────────────────────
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
fi

# State is read with Azure AD (use_azuread_auth in the backend files), which
# takes a data role on the state storage account. self-deploy.sh grants it to
# the deployer SP; an install last deployed by an older version never got it,
# so grant it here too (as you -- a no-op if it's already there).
if [[ -n "${ARM_CLIENT_ID:-}" ]]; then
  STATE_SP_OBJECT_ID=$(az ad sp show --id "${ARM_CLIENT_ID}" --query id -o tsv 2>/dev/null || true)
  STATE_STORAGE_ACCOUNT_ID=$(az storage account show --name "ekaiterraform$(cfg_get env_name)" --resource-group "${RESOURCE_GROUP_NAME}" --query id -o tsv 2>/dev/null || true)
  if [[ -n "${STATE_SP_OBJECT_ID}" && -n "${STATE_STORAGE_ACCOUNT_ID}" ]]; then
    az role assignment create --assignee-object-id "${STATE_SP_OBJECT_ID}" --assignee-principal-type ServicePrincipal \
      --role "Storage Blob Data Contributor" --scope "${STATE_STORAGE_ACCOUNT_ID}" >/dev/null 2>&1 || true
  fi
fi

# A role that was just granted can take a few minutes to apply, so init
# retries for up to 3 minutes before giving up.
terraform_init() {
  local attempt
  for attempt in $(seq 1 12); do
    terraform init -upgrade -reconfigure -backend-config="$1" 1>/dev/null && return 0
    echo "  terraform init failed (attempt ${attempt}/12) -- retrying in 15s..."
    sleep 15
  done
  return 1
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

# ── 1. Terraform destroy — examples/self-deploy/cicd FIRST ───────────────────
echo
echo "════════ terraform destroy (cicd) ════════"
cd "${REPO_ROOT}/examples/self-deploy/cicd"
terraform_init "../../../env/backend-${ENV}-cicd.tfbackend"
migrate_kubectl_provider
terraform destroy -auto-approve -compact-warnings -var-file="${CFG_FILE}"

echo
echo "✓ cicd destroyed for env=${ENV}."

# ── 2. Terraform destroy — examples/self-deploy/root (bootstrap+cluster+platform)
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

# What self-deploy.sh granted the deployer SP outside this env's resource
# group goes too, now that Terraform no longer needs it. Plain az calls, so
# they run as your own login, like the cleanup steps below.
# Exact name: --display-name alone matches by prefix.
SP_OBJECT_ID=$(az ad sp list --display-name "${SP_NAME}" --query "[?displayName=='${SP_NAME}'] | [0].id" -o tsv 2>/dev/null || echo "")

# tls.source = "key_vault": the destroy above removed ESO's access to the
# client's certificate; this removes the SP's right to grant it.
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

# network.vnet_id in another resource group: the destroy above removed AKS's
# Network Contributor on the subnet and the database's link to the VNet;
# this removes the SP's access there and the custom role self-deploy.sh made
# for it. The VNet itself is yours and stays.
VNET_ID=$(cfg_get network.vnet_id)
VNET_RG=$(cut -d/ -f5 <<<"${VNET_ID}")
if [[ -n "${VNET_ID}" && -n "${SP_OBJECT_ID}" && "$(azure_name_key "${VNET_RG}")" != "$(azure_name_key "${RESOURCE_GROUP_NAME}")" ]]; then
  AKS_SUBNET_ID=$(cfg_get network.aks_subnet_id)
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

# network.postgres_private_dns_zone_id outside this env's resource group:
# the destroy above deleted the server, and Azure its record in the zone;
# this removes the SP's Private DNS Zone Contributor there. The zone is
# yours and stays. Done here, by scope, because the sweep below only sees
# this subscription and the zone can be in another.
PG_DNS_ZONE_ID=$(cfg_get network.postgres_private_dns_zone_id)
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
# earlier run's settings (another certificate, another VNet or DNS zone).
if [[ -n "${SP_OBJECT_ID}" ]]; then
  if ! sweep_grants "${SP_OBJECT_ID}" "$(network_join_role_name "${ENV_NAME}")" "$(if cfg_bool shared_resource_group; then echo "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP_NAME}"; fi)" ""; then
    echo "⚠ Couldn't check ${SP_NAME} for grants left from earlier runs."
  fi
fi

# shared_resource_group: the custom role self-deploy.sh gave the SP on the
# group instead of Owner, and its role-assignment rights there. Removed now,
# before the SP might be: a deleted SP's assignments would keep the role from
# being deleted. (A role definition also outlives the group it was made for.)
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

# ── Optional: resource group (cascades to the tfstate storage account) ───────
# The whole group is only ever offered when nothing of anyone else's depends
# on it: never with shared_resource_group = true, never while another Ekai
# env's Terraform state is in it. A group self-deploy.sh created for this env
# (tagged ekai-managed=<env_name>) is offered with whatever is still in it
# listed; any other group only once nothing but this env's state storage
# account is left. Otherwise only that storage account goes.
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
  # Poll instead of returning right away -- a same-day redeploy of this env
  # name re-runs self-deploy.sh's own `az group create`/`az group show`
  # against this exact resource group, which fails or silently no-ops
  # against one Azure still has mid-delete (provisioningState: Deleting) if
  # we return here before it's actually gone.
  echo "  Waiting for deletion to finish (can take several minutes for a full AKS + networking + Postgres env)..."
  # The deployer SP's own "Owner" grant is scoped to exactly this resource
  # group. Once Azure's delete operation reaches the point of tearing down
  # the RG's own RBAC scope, THIS identity loses the ability to even check
  # `az group exists` on it -- well before the underlying resources are
  # actually gone. Confirmed live: polling as the scoped SP hits a wall of
  # repeated AuthorizationFailed mid-delete, which is a sign the deletion is
  # progressing (it just outran this identity's own visibility), not a
  # stuck/failed deletion. Treat that specific error as success for polling
  # purposes instead of hammering the API with it 60 times.
  DELETED=false
  for _ in $(seq 1 60); do
    # || true: az exits non-zero on exactly the AuthorizationFailed case
    # handled below, and under set -e that would end the script here --
    # skipping the deployer SP cleanup further down.
    # -o tsv: the user's own az output format (e.g. table) would never
    # read "false".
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

# ── Optional: the deployer Service Principal ──────────────────────────────────
echo
read -rp "Also delete the deployer service principal ${SP_NAME}? [y/N] " CLEAN_SP </dev/tty
if [[ "${CLEAN_SP}" =~ ^[Yy]$ ]]; then
  # az ad sp delete removes an Entra directory object -- it needs an Entra
  # role (e.g. Application Administrator), which a scoped deployer SP never
  # has (it only has Azure RBAC Owner on one resource group). The ARM_*
  # vars above only steer Terraform's own auth; this is a plain `az` CLI
  # call, so it uses whatever identity `az login` is currently on. If that's
  # still a leftover deployer SP from an earlier run (this script's local
  # az CLI identity isn't switched anywhere, so nothing catches this until
  # now), the call fails with a bare "Insufficient privileges" -- confirmed
  # live, 2026-10. Check up front and give an actionable message instead.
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
