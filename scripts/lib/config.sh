# shellcheck shell=bash
# REPO_ROOT is set by the script that sources this:
# shellcheck disable=SC2154
# ──────────────────────────────────────────────────────────────────────────────
# scripts/lib/config.sh — read an env's settings the way Terraform reads them
#
# Settings live in env/<ENV>.tfvars.json (what ekai-deployer's install.sh
# writes) or env/<ENV>.tfvars (HCL, older installs and hand-written ones).
# Instead of grepping either file, cfg_load has `terraform console` evaluate
# it against examples/self-deploy/root/variables.tf -- the config the settings
# are applied through. Scripts then see exactly what the apply will: either
# format, every default filled in, and every variable validation already run,
# before anything has been created. variables.tf needs no providers, so this
# needs no `terraform init`.
#
# Usage, from a script that set REPO_ROOT and runs with set -euo pipefail:
#   source "${SCRIPT_DIR}/lib/config.sh"
#   cfg_load "${ENV}"                 # sets CFG_FILE; exits on invalid settings
#   REGION=$(cfg_get region)          # "" when unset; nested keys: tls.source
#   if cfg_bool manage_dns_zone; then ...
# ──────────────────────────────────────────────────────────────────────────────

# Everything the scripts read. One line: older Terraform versions' console
# doesn't take multi-line input. base64 because console prints strings
# HCL-escaped ("${" comes out as "$${"), which isn't JSON. key_vault_name and
# cluster_name are the root module's own derivations (main.tf), with the
# subscription ID the provider reports -- lowercase -- standing in for the
# one it reads.
CFG_EXPR='base64encode(jsonencode({subscription_id = var.subscription_id, region = var.region, env_name = var.env_name, resource_group_name = var.resource_group_name, shared_resource_group = var.shared_resource_group, dns_zone = var.dns_zone, manage_dns_zone = var.manage_dns_zone, cicd_provider = var.cicd_provider, purge_vault_on_destroy = var.purge_vault_on_destroy, acme_email = var.acme_email, tls = var.tls, tls_name = coalesce(var.tls_name, "${var.env_name}-ekai-wildcard-tls"), namespace = var.namespace, argocd_namespace = var.argocd_namespace, argocd_ingress_host = coalesce(var.argocd_ingress_host, "argocd.${var.dns_zone}"), key_vault_name = coalesce(var.key_vault_name, substr("ekai-${var.env_name}-${replace(lower(var.subscription_id), "-", "")}", 0, 24)), cluster_name = coalesce(var.cluster_name, "ekai-saas-aks-${var.env_name}"), network = var.network, vnet_cidr = var.vnet_cidr, system_node_pool_max_count = var.system_node_pool_max_count, app_node_pool_max_count = var.app_node_pool_max_count, enable_ha = var.enable_ha}))'

# Prints the settings file for an env. Exit 1: there isn't one. Exit 2: there
# are two, and Terraform reads only the one it's given.
cfg_file_for() {
  local json="${REPO_ROOT}/env/$1.tfvars.json" hcl="${REPO_ROOT}/env/$1.tfvars"
  if [[ -f "${json}" && -f "${hcl}" ]]; then
    echo "ERROR: both ${hcl} and ${json} exist. Keep the one with this env's real settings and remove the other." >&2
    return 2
  fi
  if [[ -f "${json}" ]]; then
    echo "${json}"
  elif [[ -f "${hcl}" ]]; then
    echo "${hcl}"
  else
    return 1
  fi
}

cfg_load() {
  local env="$1" rc=0 tmp out b64
  CFG_FILE=$(cfg_file_for "${env}") || rc=$?
  if [[ ${rc} -eq 1 ]]; then
    echo "ERROR: no settings for '${env}' -- expected ${REPO_ROOT}/env/${env}.tfvars.json or ${REPO_ROOT}/env/${env}.tfvars." >&2
  fi
  [[ ${rc} -eq 0 ]] || exit 1

  tmp=$(mktemp -d)
  cp "${REPO_ROOT}/examples/self-deploy/root/variables.tf" "${tmp}/"
  # console exits 0 and still prints the value when a validation fails --
  # the failure only shows up in its errors -- and prints warnings (for
  # settings only the cicd apply uses) to stdout. So the value is picked out
  # by its shape, and an error or no value means the settings are unusable.
  # Both streams come back through the pipe, not a file: through snap's
  # terraform wrapper, stderr redirected to a file arrives empty, and a
  # failed validation would pass unnoticed.
  out=$(cd "${tmp}" && TF_INPUT=0 terraform console -no-color -var-file="${CFG_FILE}" <<<"${CFG_EXPR}" 2>&1) || true
  b64=$(grep -E '^"[A-Za-z0-9+/=]+"$' <<<"${out}" | tail -1 | tr -d '"' || true)
  if [[ -z "${b64}" ]] || grep -q '^Error:' <<<"${out}"; then
    echo "ERROR: couldn't read the settings in ${CFG_FILE}:" >&2
    if grep -q '^Error:' <<<"${out}"; then
      # The errors only, not the warnings or the value printed after them.
      awk '/^Error:/ {p = 1} /^Warning:/ || /^"[A-Za-z0-9+\/=]+"$/ {p = 0} p' <<<"${out}" >&2
    else
      echo "  a required setting is missing (subscription_id, region, env_name, resource_group_name and dns_zone have no default)." >&2
    fi
    rm -rf "${tmp:?}"
    exit 1
  fi
  rm -rf "${tmp:?}"
  CFG_JSON=$(jq -rn --arg b "${b64}" '$b | @base64d')
}

# cfg_get <key>: the setting's value; nested keys as "tls.source". Prints ""
# for null, true/false for booleans, JSON for lists and objects.
cfg_get() {
  jq -r --arg k "$1" 'getpath($k | split(".")) | if . == null then "" elif type == "string" then . else tojson end' <<<"${CFG_JSON}"
}

cfg_bool() {
  [[ "$(cfg_get "$1")" == "true" ]]
}

# cfg_path <key>: a file-path setting (tls.cert_file, tls.key_file) resolved
# the way examples/self-deploy/root resolves it -- relative to the repo root.
cfg_path() {
  local p
  p=$(cfg_get "$1")
  [[ -n "${p}" ]] || return 0
  [[ "${p}" == \~/* ]] && p="${HOME}/${p#\~/}"
  if [[ "${p}" == /* ]]; then
    echo "${p}"
  else
    echo "${REPO_ROOT}/${p}"
  fi
}
