# shellcheck shell=bash
# ──────────────────────────────────────────────────────────────────────────────
# scripts/lib/tls.sh — checks on a TLS certificate + private key for
# *.<dns_zone>. preflight.sh runs them on a certificate you bring, before
# anything is created; self-deploy.sh runs them again on the secret the
# ingresses actually use, after the deploy.
#
# Every check prints one line: ✓ fine, ⚠ works but worth fixing, ✗ won't
# work. TLS_BLOCKERS counts the ✗ lines. Only openssl commands LibreSSL
# (macOS) has too, always with -inform PEM: OpenSSL 3 otherwise also reads
# DER and PKCS#12 files, which nginx can't use.
# ──────────────────────────────────────────────────────────────────────────────

TLS_BLOCKERS=0

tls_ok() { echo "  ✓ $*"; }
tls_warn() { echo "  ⚠ $*"; }
tls_fail() {
  echo "  ✗ $*"
  TLS_BLOCKERS=$((TLS_BLOCKERS + 1))
}

# tls_covers <certificate name> <hostname>: exact match, or a wildcard
# covering exactly one label (*.example.com covers a.example.com, not
# a.b.example.com or example.com).
tls_covers() {
  local name host
  name=$(tr '[:upper:]' '[:lower:]' <<<"$1")
  host=$(tr '[:upper:]' '[:lower:]' <<<"$2")
  [[ "${name}" == "${host}" ]] && return 0
  [[ "${name}" == "*."* && "${host}" == *.* && "${host#*.}" == "${name#\*.}" ]]
}

# tls_check_cert <certificate PEM file> <dns zone> <hostname>...
# The first certificate in the file only: expiry and the names it covers.
tls_check_cert() {
  local cert="$1" zone="$2" names name host enddate missing=()
  shift 2

  enddate=$(openssl x509 -inform PEM -in "${cert}" -noout -enddate | cut -d= -f2)
  if ! openssl x509 -inform PEM -in "${cert}" -noout -checkend 0 >/dev/null; then
    tls_fail "expired on ${enddate}"
  elif ! openssl x509 -inform PEM -in "${cert}" -noout -checkend 2592000 >/dev/null; then
    tls_warn "expires on ${enddate} -- within 30 days. Nothing renews a certificate you bring; replace it before then."
  else
    tls_ok "valid until ${enddate}"
  fi

  # Browsers only look at the subject alternative names, not the CN.
  names=$(openssl x509 -inform PEM -in "${cert}" -noout -text | sed -n '/Subject Alternative Name/{n;p;}' | tr ',' '\n' | sed -n 's/^ *DNS://p')
  for host in "$@"; do
    local covered=false
    while IFS= read -r name; do
      [[ -n "${name}" ]] && tls_covers "${name}" "${host}" && covered=true
    done <<<"${names}"
    [[ "${covered}" == "true" ]] || missing+=("${host}")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    tls_fail "doesn't cover ${missing[*]} (it covers: $(echo "${names:-nothing}" | paste -sd' ' -)). It needs *.${zone}, or every one of these names."
  elif grep -qix "\*\.${zone//./\\.}" <<<"${names}"; then
    tls_ok "covers *.${zone}"
  else
    tls_warn "covers today's hostnames ($*) but not *.${zone} -- a hostname added later would need a new certificate."
  fi
}

# tls_check_pem <certificate PEM file> <private key PEM file> <dns zone> <hostname>...
# The certificate file is the server certificate followed by its
# intermediate(s), which is what nginx serves as-is.
tls_check_pem() {
  local cert="$1" key="$2" zone="$3" tmp n
  shift 3

  if ! grep -q -- '-----BEGIN CERTIFICATE-----' "${cert}" || ! openssl x509 -inform PEM -in "${cert}" -noout 2>/dev/null; then
    tls_fail "${cert} isn't a PEM certificate. A .pfx/.p12 file needs converting first (see the README's TLS section)."
    return 0
  fi
  if ! grep -q -- '-----BEGIN' "${key}" || ! openssl pkey -inform PEM -in "${key}" -noout -passin pass: </dev/null 2>/dev/null; then
    tls_fail "${key} isn't an unencrypted PEM private key. If it has a passphrase, remove it: openssl pkey -in ${key} -out <new file>"
    return 0
  fi
  if [[ "$(openssl x509 -inform PEM -in "${cert}" -noout -pubkey)" != "$(openssl pkey -inform PEM -in "${key}" -pubout)" ]]; then
    tls_fail "the private key doesn't belong to the first certificate in ${cert} (the server certificate has to come first, then its intermediates)."
    return 0
  fi
  tls_ok "the private key matches the certificate"

  tls_check_cert "${cert}" "${zone}" "$@"

  tmp=$(mktemp -d)
  awk '/BEGIN CERTIFICATE/{n++} n==1' "${cert}" >"${tmp}/leaf.pem"
  awk '/BEGIN CERTIFICATE/{n++} n>1' "${cert}" >"${tmp}/chain.pem"
  n=$(grep -c 'BEGIN CERTIFICATE' "${cert}" || true)
  if { [[ "${n}" -gt 1 ]] && openssl verify -untrusted "${tmp}/chain.pem" "${tmp}/leaf.pem" >/dev/null 2>&1; } ||
    { [[ "${n}" -eq 1 ]] && openssl verify "${tmp}/leaf.pem" >/dev/null 2>&1; }; then
    tls_ok "the chain verifies against this machine's trusted CAs"
  elif [[ "${n}" -eq 1 ]]; then
    tls_warn "no intermediate certificate after the server certificate, and it doesn't verify on its own. Browsers often cope; curl, API clients and some phones won't. Append your CA's intermediate certificate(s) to the file."
  else
    tls_warn "the chain doesn't verify against this machine's trusted CAs. Expected for a private/internal CA (clients need that CA installed); otherwise check the intermediates are complete and in order."
  fi
  rm -rf "${tmp:?}"
}
