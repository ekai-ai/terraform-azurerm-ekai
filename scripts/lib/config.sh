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

# The console expression: every non-sensitive variable in variables.tf, so a
# new setting is readable without touching this file, plus the names the root
# module derives when they're left null (main.tf) -- key_vault_name with the
# subscription ID the provider reports, lowercase, standing in for the one it
# reads. One line: older Terraform versions' console doesn't take multi-line
# input. base64 because console prints strings HCL-escaped ("${" comes out as
# "$${"), which isn't JSON.
CFG_DERIVED='tls_name = coalesce(var.tls_name, "${var.env_name}-ekai-wildcard-tls"), argocd_ingress_host = coalesce(var.argocd_ingress_host, "argocd.${var.dns_zone}"), key_vault_name = coalesce(var.key_vault_name, substr("ekai-${var.env_name}-${replace(lower(var.subscription_id), "-", "")}", 0, 24)), cluster_name = coalesce(var.cluster_name, "ekai-saas-aks-${var.env_name}")'

cfg_expr() {
  local fields
  fields=$(awk '
    /^variable "/ { n = $2; gsub(/"/, "", n); names[++c] = n; next }
    /^[ \t]*sensitive[ \t]*=[ \t]*true/ { sens[c] = 1 }
    END { for (i = 1; i <= c; i++) if (!sens[i]) { printf "%s%s = var.%s", sep, names[i], names[i]; sep = ", " } }
  ' "$1")
  echo "base64encode(jsonencode(merge({${fields}}, {${CFG_DERIVED}})))"
}

# The variables without a default, for the "missing setting" error.
cfg_required() {
  awk '
    /^variable "/ { n = $2; gsub(/"/, "", n); names[++c] = n; next }
    /^[ \t]*default[ \t]*=/ { def[c] = 1 }
    END { for (i = 1; i <= c; i++) if (!def[i]) { printf "%s%s", sep, names[i]; sep = ", " } }
  ' "$1"
}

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
  out=$(cd "${tmp}" && TF_INPUT=0 terraform console -no-color -var-file="${CFG_FILE}" <<<"$(cfg_expr "${tmp}/variables.tf")" 2>&1) || true
  b64=$(grep -E '^"[A-Za-z0-9+/=]+"$' <<<"${out}" | tail -1 | tr -d '"' || true)
  if [[ -z "${b64}" ]] || grep -q '^Error:' <<<"${out}"; then
    echo "ERROR: couldn't read the settings in ${CFG_FILE}:" >&2
    if grep -q '^Error:' <<<"${out}"; then
      # The errors only, not the warnings or the value printed after them.
      awk '/^Error:/ {p = 1} /^Warning:/ || /^"[A-Za-z0-9+\/=]+"$/ {p = 0} p' <<<"${out}" >&2
    else
      echo "  a required setting is missing. These have no default: $(cfg_required "${tmp}/variables.tf")" >&2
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

# ── A copy of the settings next to the state ─────────────────────────────────
# env/ is gitignored and holds secrets, so it exists only where the env was
# deployed from. init-state-backend.sh copies the settings (and a tls.source =
# "file" certificate) into the state container on every run, and
# self-deploy-destroy.sh puts them back with cfg_restore when env/ is gone.
# The state in the same container already holds all of these values.
CFG_CONTAINER="ekaitfstate"

_cfg_blob() {
  az storage blob "$1" --account-name "$2" --container-name "${CFG_CONTAINER}" --auth-mode login --only-show-errors "${@:3}"
}

# cfg_write_backend <env> <resource_group> <storage_account> <env_name>
cfg_write_backend() {
  local state
  for state in combined cicd; do
    cat >"${REPO_ROOT}/env/backend-$1$([[ ${state} == cicd ]] && echo -cicd).tfbackend" <<EOT
resource_group_name  = "$2"
storage_account_name = "$3"
container_name       = "${CFG_CONTAINER}"
key                  = "$4/${state}.tfstate"
use_azuread_auth     = true
EOT
  done
}

# cfg_backup <storage_account>, after cfg_load.
cfg_backup() {
  local prefix f ext=tfvars
  prefix="$(cfg_get env_name)/settings"
  [[ "${CFG_FILE}" == *.json ]] && ext=tfvars.json
  _cfg_blob upload "$1" --name "${prefix}/settings.${ext}" --file "${CFG_FILE}" --overwrite >/dev/null || return 1
  if [[ "$(cfg_get tls.source)" == "file" ]]; then
    for f in cert_file key_file; do
      _cfg_blob upload "$1" --name "${prefix}/tls/${f}" --file "$(cfg_path "tls.${f}")" --overwrite >/dev/null || return 1
    done
  fi
}

# cfg_restore <env>: writes env/<env>.tfvars(.json), the backend files and a
# "file" certificate from ekaiterraform<env>, so it finds envs whose env_name
# is <env>; then cfg_load. The newest copy wins if the env changed format.
cfg_restore() {
  local account="ekaiterraform$1" prefix="$1/settings" name file f dest
  name=$(_cfg_blob list "${account}" --prefix "${prefix}/settings." \
    --query 'sort_by([], &properties.lastModified)[-1].name' -o tsv) || return 1
  if [[ -z "${name}" ]]; then
    echo "ERROR: no copy of the settings in ${account}/${CFG_CONTAINER}/${prefix}/. init-state-backend.sh" >&2
    echo "  puts it there; this env hasn't been deployed since that was added." >&2
    return 1
  fi
  file="${REPO_ROOT}/env/$1.${name##*/settings.}"
  mkdir -p "${REPO_ROOT}/env"
  (umask 077 && _cfg_blob download "${account}" --name "${name}" --file "${file}" >/dev/null) || return 1
  cfg_load "$1"
  if [[ "$(cfg_get tls.source)" == "file" ]]; then
    for f in cert_file key_file; do
      dest=$(cfg_path "tls.${f}")
      [[ -f "${dest}" ]] && continue
      mkdir -p "$(dirname "${dest}")" || return 1
      (umask 077 && _cfg_blob download "${account}" --name "${prefix}/tls/${f}" --file "${dest}" >/dev/null) || return 1
    done
  fi
  cfg_write_backend "$1" "$(cfg_get resource_group_name)" "${account}" "$1"
}
