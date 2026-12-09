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

# Lowercase, no spaces, for comparing Azure names: a location comes back as
# "northeurope" in some places and "North Europe" in others, and resource
# group names are case-insensitive.
azure_name_key() { tr -d ' ' <<<"$1" | tr '[:upper:]' '[:lower:]'; }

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
else
  check_warn "az isn't logged in to subscription $(cfg_get subscription_id) -- skipping the checks that need Azure."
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
