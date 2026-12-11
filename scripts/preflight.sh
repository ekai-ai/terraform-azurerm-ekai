#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# preflight.sh  —  read-only checks before self-deploy.sh creates anything
#
# Usage:  ./scripts/preflight.sh <ENV>
#
# Changes nothing. Checks:
#   - the settings in env/<ENV>.tfvars.json or env/<ENV>.tfvars: every
#     Terraform variable validation, run now instead of mid-deploy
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
# Requires: terraform, jq, openssl; az (logged in) for tls.source = key_vault.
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

# Key Vault: the vault itself (control plane -- subscription Owner can read
# it), then the certificate (data plane -- needs a Key Vault data role, which
# Owner doesn't include, so not being able to read it is only a warning).
check_key_vault_certificate() {
  local kv_id cert_name vault tmp kv_json cert_json err my_tenant kv_tenant
  kv_id=$(cfg_get tls.key_vault_id)
  cert_name=$(cfg_get tls.key_vault_certificate_name)
  vault="${kv_id##*/}"

  command -v az >/dev/null 2>&1 || { tls_fail "az is required to check a Key Vault certificate."; return 0; }
  tmp=$(mktemp -d)

  # az keyvault show takes a name and group, not --ids.
  if ! kv_json=$(az keyvault show --name "${vault}" --resource-group "$(cut -d/ -f5 <<<"${kv_id}")" \
    --subscription "$(cut -d/ -f3 <<<"${kv_id}")" -o json 2>"${tmp}/err"); then
    tls_fail "can't read Key Vault ${kv_id} -- check tls.key_vault_id, and that your account can see that vault ($(head -1 "${tmp}/err"))."
    rm -rf "${tmp:?}"
    return 0
  fi

  if [[ "$(jq -r '.properties.enableRbacAuthorization // false' <<<"${kv_json}")" != "true" ]]; then
    tls_fail "${vault} uses access policies, not Azure RBAC. ESO gets read access through an Azure role assignment, which an access-policy vault ignores. Switch the vault to Azure RBAC (its access policies stop applying), or export the certificate and use tls.source = \"file\"."
  fi
  my_tenant=$(az account show --subscription "$(cfg_get subscription_id)" --query tenantId -o tsv)
  kv_tenant=$(jq -r '.properties.tenantId' <<<"${kv_json}")
  if [[ "${kv_tenant}" != "${my_tenant}" ]]; then
    tls_fail "${vault} is in another Entra tenant (${kv_tenant}). ESO's managed identity can only read vaults in this subscription's tenant (${my_tenant})."
  fi
  # The cluster reaches the vault like any client: over the public endpoint
  # unless the vault has a private endpoint in a network the cluster can
  # route to (with the vault's private DNS zone linked). Neither is
  # something Terraform sets up for a vault it doesn't own, so warn rather
  # than fail -- the client may well have that network in place.
  if [[ "$(jq -r '.properties.publicNetworkAccess // "Enabled"' <<<"${kv_json}")" == "Disabled" ]]; then
    tls_warn "${vault} has public network access disabled, so the cluster can only reach it through a private endpoint in a network the cluster is connected to, with the vault's private DNS zone linked. Without that, the certificate never syncs into the cluster."
  elif [[ "$(jq -r '.properties.networkAcls.defaultAction // "Allow"' <<<"${kv_json}")" == "Deny" ]]; then
    tls_warn "${vault}'s firewall is on. The cluster reads the certificate over the vault's public endpoint, so the firewall has to allow the cluster's outbound IP (self-deploy.sh shows how to find it if the certificate doesn't sync)."
  fi

  if cert_json=$(az keyvault certificate show --vault-name "${vault}" --name "${cert_name}" -o json 2>"${tmp}/err"); then
    if [[ "$(jq -r '.attributes.enabled' <<<"${cert_json}")" != "true" ]]; then
      tls_fail "certificate ${cert_name} is disabled in ${vault}."
    fi
    if [[ "$(jq -r '.policy.keyProperties.exportable' <<<"${cert_json}")" != "true" ]]; then
      tls_fail "certificate ${cert_name}'s private key isn't exportable, so nothing outside the vault can read it -- and nginx needs it. Import or create the certificate again with an exportable key."
    fi
    # .cer is null until a version has been issued (a pending request).
    if [[ -z "$(jq -r '.cer // empty' <<<"${cert_json}")" ]]; then
      tls_fail "certificate ${cert_name} in ${vault} has no issued version yet -- finish its pending request first."
    elif ! { jq -r '.cer' <<<"${cert_json}" | openssl base64 -d -A >"${tmp}/cert.der" &&
      openssl x509 -inform DER -in "${tmp}/cert.der" -out "${tmp}/cert.pem" 2>/dev/null; }; then
      tls_fail "couldn't read certificate ${cert_name} from ${vault} as an X.509 certificate."
    else
      tls_check_cert "${tmp}/cert.pem" "${DNS_ZONE}" "${HOSTS[@]}"
    fi
  else
    err=$(cat "${tmp}/err")
    if grep -q 'CertificateNotFound' <<<"${err}"; then
      tls_fail "certificate ${cert_name} not found in ${vault} -- check tls.key_vault_certificate_name."
    elif grep -q 'ForbiddenByRbac' <<<"${err}"; then
      tls_warn "your account can't read certificates in ${vault} (that needs a Key Vault data role such as Key Vault Certificate User -- Owner doesn't include one). Skipping the certificate checks; self-deploy.sh checks the certificate after ESO syncs it."
    elif grep -qE 'ForbiddenByFirewall|ForbiddenByConnection|not authorized' <<<"${err}"; then
      tls_warn "${vault}'s firewall blocks this machine. Skipping the certificate checks; self-deploy.sh checks the certificate after ESO syncs it."
    else
      tls_warn "couldn't read certificate ${cert_name} ($(head -1 <<<"${err}")). Skipping the certificate checks; self-deploy.sh checks it after ESO syncs it."
    fi
  fi
  rm -rf "${tmp:?}"
}

case "${TLS_SOURCE}" in
  letsencrypt)
    echo "  ✓ TLS: Let's Encrypt issues and renews the certificate for *.${DNS_ZONE}"
    ;;
  file)
    CERT_FILE=$(cfg_path tls.cert_file)
    KEY_FILE=$(cfg_path tls.key_file)
    echo "  TLS: your certificate files ${CERT_FILE} and ${KEY_FILE}"
    if [[ ! -r "${CERT_FILE}" || ! -r "${KEY_FILE}" ]]; then
      tls_fail "can't read $([[ -r "${CERT_FILE}" ]] || echo "${CERT_FILE} ")$([[ -r "${KEY_FILE}" ]] || echo "${KEY_FILE}") -- check tls.cert_file and tls.key_file (relative paths are relative to ${REPO_ROOT})."
    else
      tls_check_pem "${CERT_FILE}" "${KEY_FILE}" "${DNS_ZONE}" "${HOSTS[@]}"
    fi
    ;;
  key_vault)
    echo "  TLS: your certificate $(cfg_get tls.key_vault_certificate_name) in Key Vault $(cfg_get tls.key_vault_id | sed 's|.*/||')"
    check_key_vault_certificate
    ;;
esac

if [[ ${TLS_BLOCKERS} -gt 0 ]]; then
  echo "✗ Preflight failed -- fix the ✗ above and run again. Nothing was created."
  exit 1
fi
echo "✓ Preflight passed."
