#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# init-state-backend.sh  —  Azure Terraform state bootstrap
#
# Usage:  ./scripts/init-state-backend.sh <ENV>
#
# Creates (or verifies) the resource group (Terraform only reads it), the
# ekaiterraform<env_name> storage account and its state container, grants you
# Storage Blob Data Contributor on it, and writes env/backend-<ENV>.tfbackend
# and env/backend-<ENV>-cicd.tfbackend. Idempotent.
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# ── Args ──────────────────────────────────────────────────────────────────────
if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <ENV>"
  echo "  ENV  the settings to use: env/<ENV>.tfvars.json or env/<ENV>.tfvars"
  exit 1
fi
ENV="$1"

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
# shellcheck source=lib/azure.sh
source "${SCRIPT_DIR}/lib/azure.sh"
cfg_load "${ENV}"
REGION=$(cfg_get region)
RESOURCE_GROUP_NAME=$(cfg_get resource_group_name)

# Named from env_name, not the ENV argument: cicd/providers.tf's remote-state
# read derives the storage account from var.env_name alone.
ENV_PREFIX=$(cfg_get env_name)

if [[ ! "${ENV_PREFIX}" =~ ^[a-z0-9]{1,11}$ ]]; then
  echo "ERROR: env_name ('${ENV_PREFIX}') must be 1-11 lowercase letters/digits only --"
  echo "  storage account name 'ekaiterraform${ENV_PREFIX}' must fit in Azure's"
  echo "  24-char, lowercase-alphanumeric-only limit."
  exit 1
fi

STORAGE_ACCOUNT="ekaiterraform${ENV_PREFIX}"
CONTAINER="${CFG_CONTAINER}"

echo "==> Resource group: ${RESOURCE_GROUP_NAME} (region: ${REGION})"
echo "==> State storage account: ${STORAGE_ACCOUNT}"
echo "==> State container: ${CONTAINER}"

# ── Resource group ────────────────────────────────────────────────────────────
# Creating an existing group would replace its tags, so a failed check stops
# here rather than counting as "doesn't exist".
if ! RG_EXISTS=$(az group exists --name "${RESOURCE_GROUP_NAME}" -o tsv); then
  echo "ERROR: couldn't check whether resource group ${RESOURCE_GROUP_NAME} exists."
  exit 1
fi
if [[ "${RG_EXISTS}" == "true" ]]; then
  echo "==> Resource group already exists — skipping creation."
else
  echo "==> Creating resource group..."
  az group create --name "${RESOURCE_GROUP_NAME}" --location "${REGION}" --tags "${EKAI_MANAGED_TAG}=${ENV_PREFIX}" >/dev/null
fi

# ── Storage account ───────────────────────────────────────────────────────────
if az storage account show --name "${STORAGE_ACCOUNT}" --resource-group "${RESOURCE_GROUP_NAME}" >/dev/null 2>&1; then
  echo "==> Storage account already exists — skipping creation."
else
  echo "==> Creating storage account..."
  az storage account create \
    --name "${STORAGE_ACCOUNT}" \
    --resource-group "${RESOURCE_GROUP_NAME}" \
    --location "${REGION}" \
    --sku Standard_LRS \
    --kind StorageV2 \
    --min-tls-version TLS1_2 \
    --allow-blob-public-access false \
    --allow-shared-key-access false >/dev/null
fi

# ── RBAC: Storage Blob Data Contributor for the deploying principal ──────────
# The backend uses Azure AD auth (key access is off), which needs a data role:
# Owner on the resource group doesn't include one.
CALLER_OBJECT_ID=$(az ad signed-in-user show --query id -o tsv 2>/dev/null || \
  az account show --query user.name -o tsv | xargs -I{} az ad sp show --id {} --query id -o tsv 2>/dev/null || true)
STORAGE_ACCOUNT_ID=$(az storage account show --name "${STORAGE_ACCOUNT}" --resource-group "${RESOURCE_GROUP_NAME}" --query id -o tsv)

if [[ -n "${CALLER_OBJECT_ID}" ]]; then
  echo "==> Granting Storage Blob Data Contributor to ${CALLER_OBJECT_ID}..."
  CALLER_TYPE=ServicePrincipal
  az ad signed-in-user show >/dev/null 2>&1 && CALLER_TYPE=User
  az role assignment create \
    --assignee-object-id "${CALLER_OBJECT_ID}" \
    --assignee-principal-type "${CALLER_TYPE}" \
    --role "Storage Blob Data Contributor" \
    --scope "${STORAGE_ACCOUNT_ID}" >/dev/null 2>&1 || \
    echo "    (role assignment already exists or is still propagating — safe to ignore if init succeeds)"
else
  echo "WARNING: could not resolve the signed-in principal's object ID -- skipping RBAC grant."
  echo "  Grant 'Storage Blob Data Contributor' on ${STORAGE_ACCOUNT_ID} manually if 'terraform init' gets a 403."
fi

# ── Blob container ────────────────────────────────────────────────────────────
if az storage container show --name "${CONTAINER}" --account-name "${STORAGE_ACCOUNT}" --auth-mode login >/dev/null 2>&1; then
  echo "==> Container already exists — skipping creation."
else
  echo "==> Creating container (retrying briefly for RBAC propagation)..."
  CONTAINER_CREATED=false
  for i in $(seq 1 12); do
    if az storage container create --name "${CONTAINER}" --account-name "${STORAGE_ACCOUNT}" --auth-mode login >/dev/null 2>&1; then
      CONTAINER_CREATED=true
      break
    fi
    echo "    attempt ${i}/12 failed, retrying in 10s..."
    sleep 10
  done
  if [[ "${CONTAINER_CREATED}" != "true" ]]; then
    echo "ERROR: couldn't create the ${CONTAINER} container in ${STORAGE_ACCOUNT} after 2 minutes."
    echo "  Your account needs Storage Blob Data Contributor on ${STORAGE_ACCOUNT_ID} (granted above"
    echo "  unless that failed), and Azure can take a few minutes to apply a new role. Re-run in a bit."
    exit 1
  fi
fi

# ── Backend files, and a copy of the settings ─────────────────────────────────
# self-deploy-destroy.sh restores env/ from the copy if it's lost.
ENV_DIR="${REPO_ROOT}/env"
cfg_write_backend "${ENV}" "${RESOURCE_GROUP_NAME}" "${STORAGE_ACCOUNT}" "${ENV_PREFIX}"
if ! cfg_backup "${STORAGE_ACCOUNT}"; then
  echo "ERROR: couldn't copy ${CFG_FILE} into ${STORAGE_ACCOUNT}/${CONTAINER}."
  exit 1
fi
echo "==> Settings copied to ${STORAGE_ACCOUNT}/${CONTAINER}/${ENV_PREFIX}/settings/."

echo ""
echo "✓ Done. Backend files written to ${ENV_DIR}/backend-${ENV}.tfbackend and backend-${ENV}-cicd.tfbackend"
echo ""
echo "Apply order:"
echo "  cd examples/self-deploy/root && terraform init -backend-config=../../../env/backend-${ENV}.tfbackend && terraform apply -var-file=${CFG_FILE}"
echo "  cd ../cicd                   && terraform init -backend-config=../../../env/backend-${ENV}-cicd.tfbackend && terraform apply -var-file=${CFG_FILE}"
echo "(scripts/self-deploy.sh does both of these for you, in order.)"
