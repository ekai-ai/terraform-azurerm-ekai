# shellcheck shell=bash
# Availability zones the subscription can use, from Azure's SKU lists, against
# the zones, VM sizes and PostgreSQL SKU in the settings. A subscription can be
# limited to some of a region's zones; AKS then fails with
# AvailabilityZoneNotSupported.

# _zones_timeout: `timeout 300` where there is one (not on stock macOS).
_zones_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 300 "$@"
  else
    "$@"
  fi
}

# zones_vm_skus <subscription> <region>: the region's VM sizes with this
# subscription's restrictions. The API filters by location; az vm list-skus
# fetches every region's and filters locally, which takes minutes.
zones_vm_skus() {
  _zones_timeout az rest --method get --only-show-errors \
    --url "https://management.azure.com/subscriptions/$1/providers/Microsoft.Compute/skus?api-version=2021-07-01&\$filter=location eq '$2'" \
    --query "value[?resourceType=='virtualMachines']" -o json
}

# zones_pg_skus <subscription> <region>: PostgreSQL Flexible Server's
# capabilities in the region.
zones_pg_skus() {
  _zones_timeout az postgres flexible-server list-skus --subscription "$1" --location "$2" --only-show-errors -o json
}

# zones_plan <VM SKUs file> <PostgreSQL capabilities file, or ""> <region>
# <settings JSON: {zones, vm_size, app_vm_size, postgres_sku, enable_ha}>:
# what fits and what doesn't, as JSON:
#   vm[]       per size setting: state ok | missing | location, usable zones
#   bad[]      per size setting: configured zones it can't use
#   pg         state ok | missing | unknown, zones, zone_redundant
#   primary_ok, standby, ha_ok
#   needs_fix  the settings would fail the apply
#   fix        {zones, enable_ha} that would work, or null if none would
zones_plan() {
  # Files: the region's SKU list is a few MB, too long for an argument.
  jq -n --slurpfile skus "$1" --slurpfile pgcaps "${2:-/dev/null}" --arg region "$3" --argjson cfg "$4" '
    def key: ascii_downcase | gsub(" "; "");
    def zsort: sort_by(try tonumber catch 0);
    ($skus[0] // []) as $skus | ($pgcaps[0] // null) as $pgcaps |
    def holds($z): . as $l | $l != null and any($l[]; . == $z);

    def vm($setting; $size):
      [$skus[] | select((.name | ascii_downcase) == ($size | ascii_downcase))] | first as $s
      | if $s == null then {setting: $setting, size: $size, state: "missing", zones: []}
        else
          [$s.restrictions[]? | select(.reasonCode == "NotAvailableForSubscription")] as $r
          | ([$s.locationInfo[]? | select((.location | key) == ($region | key))] | first // {}) as $li
          | if any($r[]; .type == "Location" and any(.restrictionInfo.locations[]?; key == ($region | key)))
            then {setting: $setting, size: $size, state: "location", zones: []}
            else {setting: $setting, size: $size, state: "ok",
                  zones: ((($li.zones // []) - [$r[] | select(.type == "Zone") | .restrictionInfo.zones[]?]) | unique | zsort)}
            end
        end;

    def pg($name):
      ([$name | capture("^(?<tier>B|GP|MO)_(?<size>.+)$")] | first) as $p
      | if $pgcaps == null or $p == null then {state: "unknown"}
        else
          {"B": "Burstable", "GP": "GeneralPurpose", "MO": "MemoryOptimized"}[$p.tier] as $edition
          | [$pgcaps[]?.supportedServerEditions[]? | select(.name == $edition)
             | .supportedServerSkus[]? | select((.name | ascii_downcase) == ($p.size | ascii_downcase))] | first as $s
          | if $s == null then {state: "missing"}
            else {state: "ok", zones: (($s.supportedZones // []) | zsort),
                  zone_redundant: (any($s.supportedHaMode[]?; . == "ZoneRedundant")
                                   and all($pgcaps[]?; .zoneRedundantHaSupported != "Disabled"))}
            end
        end;

    ($cfg.zones // []) as $z
    | [vm("vm_size"; $cfg.vm_size), vm("app_vm_size"; $cfg.app_vm_size)] as $vm
    | pg($cfg.postgres_sku) as $pg
    | (if $pg.state == "ok" then $pg.zones else null end) as $pgz
    | ($vm | map(select(.state == "ok")) | length == 2) as $sizes_ok
    | [$vm[] | select(.state == "ok") | . as $v | {setting, size, zones: [$z[] | . as $x | select(($v.zones | holds($x)) | not)]} | select(.zones != [])] as $bad
    | (if $sizes_ok then $vm[0].zones - ($vm[0].zones - $vm[1].zones) else [] end) as $both
    # The primary is the first zone, the standby the next different one; with
    # no zones, "1" and "2" for HA, otherwise Azure picks
    # (modules/postgresql_server).
    | (if $z != [] then $z[0] elif $cfg.enable_ha then "1" else null end) as $primary
    | (if $z == [] then "2" else ([$z[] | select(. != $z[0])] | first) end) as $standby
    | ($pg.state != "ok") as $pg_unknown
    | ($primary == null or $pg_unknown or ($pgz | holds($primary))) as $primary_ok
    | (($cfg.enable_ha | not) or $pg_unknown or
       ($standby != null and $pg.zone_redundant and ($pgz | holds($standby)))) as $ha_ok
    | ($bad != [] or ($primary_ok | not) or ($ha_ok | not)) as $needs_fix
    # Keep the configured order, minus the zones a size cannot use, with the
    # ones PostgreSQL can use first: it takes the first two.
    | (if $z == [] then [] else
         ([$z[] | . as $x | select($both | holds($x))] | if . == [] then $both else . end)
         | if $pg_unknown then . else
             [.[] | . as $x | select($pgz | holds($x))] + [.[] | . as $x | select($pgz | holds($x) | not)]
           end
       end) as $zones
    | (if $z == [] then "1" else $zones[0] end) as $fix_primary
    | (if $z == [] then "2" else $zones[1] end) as $fix_standby
    | (if $sizes_ok and ($z == [] or $zones != []) and ($pg_unknown or ($pgz | holds($fix_primary)) or ($z == [] and ($cfg.enable_ha | not)))
       then {zones: $zones,
             enable_ha: ($cfg.enable_ha and $fix_standby != null and
                         ($pg_unknown or ($pg.zone_redundant and ($pgz | holds($fix_standby)))))}
       else null end) as $fix
    | {vm: $vm, bad: $bad, pg: $pg, primary: $primary, standby: $standby,
       primary_ok: $primary_ok, ha_ok: $ha_ok, needs_fix: $needs_fix, fix: $fix}'
}

# zones_apply_fix <settings file> <fix JSON: {zones, enable_ha?}>: writes the
# fix's zones, and enable_ha = false if it has that, into a .tfvars.json,
# keeping every other key and the file's 600 mode.
zones_apply_fix() {
  local file="$1" fix="$2" tmp
  tmp=$(mktemp "${file}.XXXXXX") || return 1
  chmod 600 "${tmp}"
  if ! jq --argjson fix "${fix}" '. + $fix' "${file}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  mv "${tmp}" "${file}"
}

# zones_fix_what <fix JSON>: the fix as "key = value and ...".
zones_fix_what() {
  jq -r 'to_entries | map("\(.key) = \(.value | tojson)") | join(" and ")' <<<"$1"
}

# zones_add_fix <fix file> <fix JSON>: merges the fix into the file.
zones_add_fix() {
  local merged
  merged=$(jq -c -s --argjson add "$2" '(.[0] // {}) + $add' "$1" 2>/dev/null) || merged=$(jq -c -n --argjson add "$2" '$add')
  echo "${merged}" >"$1"
}

# zones_offer_fix <settings file> <fix JSON>: asks on the terminal whether to
# write the fix. Returns 1 if it isn't written (no, or no terminal).
zones_offer_fix() {
  local file="$1" fix="$2" what answer
  what=$(zones_fix_what "${fix}")
  if ! { : </dev/tty; } 2>/dev/null; then
    echo "No terminal to ask on: set ${what} in ${file} and run again."
    return 1
  fi
  read -rp "Update ${file} to ${what}? [Y/n] " answer </dev/tty
  if [[ -n "${answer}" && ! "${answer}" =~ ^[Yy] ]]; then
    echo "Left ${file} as it is. Set ${what} there and run again."
    return 1
  fi
  zones_apply_fix "${file}" "${fix}" || { echo "ERROR: couldn't write ${file}."; return 1; }
  echo "==> Updated ${file}: ${what}"
}

# zones_suggest_sizes <vm skus file> <size> [family to put last]: up to four
# D-series sizes this subscription can use in the region with the same vCPUs
# and CPU type as <size>, one per line: the same letters (e.g. "as") first,
# sizes of <family> last (so two pools needn't share one family's quota).
zones_suggest_sizes() {
  jq -r --arg size "$2" --arg avoid "${3:-}" '
    def cap($n): [.capabilities[]? | select(.name == $n) | .value][0];
    def letters: (.name | ascii_downcase | capture("^standard_d[0-9]+(?<l>[a-z]*)_") .l) // "";
    (map(select((.name | ascii_downcase) == ($size | ascii_downcase))) | first) as $want
    | if $want == null then empty else
        ($want | cap("vCPUs")) as $v | (($want | cap("CpuArchitectureType")) // "x64") as $arch
        | ($want | letters) as $l
        | [.[] | select((.restrictions // []) | length == 0)
            | select(.name | test("^Standard_D"))
            | select(cap("vCPUs") == $v and ((cap("CpuArchitectureType") // "x64") == $arch) and cap("PremiumIO") == "True")
            | {name, same: (letters == $l), avoid: (.family == $avoid)}]
        | unique_by(.name) | sort_by(.avoid, (.same | not), .name) | .[:4][] | .name
      end' "$1" 2>/dev/null || true
}

# zones_size_family <vm skus file> <size>: the size's quota family.
zones_size_family() {
  jq -r --arg size "$2" 'map(select((.name | ascii_downcase) == ($size | ascii_downcase)))[0].family // empty' "$1" 2>/dev/null || true
}
