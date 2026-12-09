# shellcheck shell=bash
# AKS_RESERVED_RANGES is used by the script that sources this:
# shellcheck disable=SC2034
# ──────────────────────────────────────────────────────────────────────────────
# scripts/lib/net.sh — IPv4 range arithmetic for preflight.sh's network checks
#
# The same overlap test as modules/aks's preconditions, so preflight can make
# it before anything is created instead of at plan time. IPv6 ranges are
# skipped: the cluster's own ranges are IPv4.
# ──────────────────────────────────────────────────────────────────────────────

# ip_to_int 10.1.0.0 -> 167837696
ip_to_int() {
  local a b c d
  IFS=. read -r a b c d <<<"$1"
  echo $(((a << 24) | (b << 16) | (c << 8) | d))
}

# cidr_overlap 10.0.0.0/8 10.1.0.0/16: succeeds when the two IPv4 ranges
# share an address -- they're the same network at the shorter of their two
# prefix lengths.
cidr_overlap() {
  local a_ip=${1%/*} a_len=${1#*/} b_ip=${2%/*} b_len=${2#*/} len mask
  [[ "${a_ip}" == *:* || "${b_ip}" == *:* ]] && return 1
  len=$((a_len < b_len ? a_len : b_len))
  mask=$(((0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF))
  [[ $(($(ip_to_int "${a_ip}") & mask)) -eq $(($(ip_to_int "${b_ip}") & mask)) ]]
}

# AKS refuses these for the VNet and for its own service and pod ranges
# (modules/aks's aks_reserved_ranges).
AKS_RESERVED_RANGES="169.254.0.0/16 172.30.0.0/16 172.31.0.0/16 192.0.2.0/24"
