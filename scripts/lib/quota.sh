# shellcheck shell=bash
# vCPU quota for the node pools: each VM size's family quota and the
# region's total, against what the pools need to start and at their peak.

# quota_plan <VM SKUs file (zones_vm_skus)> <usage file (az vm list-usage)>
# <settings JSON: {vm_size, app_vm_size, system_min, system_max, app_min,
# app_max}>: one row per quota the pools use, as JSON:
#   {name, limit, used, free, start, peak}
# start: vCPUs for the pools' minimum node counts; peak: their maximums plus
# upgrade surge (60% system, 50% app, rounded up, as modules/aks). A size
# whose family or vCPU count isn't in the SKU list is left out.
quota_plan() {
  jq -n --slurpfile skus "$1" --slurpfile usage "$2" --argjson cfg "$3" '
    ($skus[0] // []) as $skus | ($usage[0] // []) as $usage
    | def size($name): [$skus[] | select((.name | ascii_downcase) == ($name | ascii_downcase))] | first
        | if . == null then null
          else {family, vcpus: ([.capabilities[]? | select(.name == "vCPUs") | .value | tonumber] | first)} end;
    # az vm list-usage gives limit and currentValue as strings.
    ([$usage[] | {key: .name.value, value: {name: .localName, limit: (.limit | tonumber), used: (.currentValue | tonumber)}}] | from_entries) as $q
    | [{size: size($cfg.vm_size), start: $cfg.system_min, peak: ($cfg.system_max + (($cfg.system_max * 6 + 9) / 10 | floor))},
       {size: size($cfg.app_vm_size), start: $cfg.app_min, peak: ($cfg.app_max + (($cfg.app_max + 1) / 2 | floor))}]
    | map(select(.size.family != null and .size.vcpus != null)
          | {family: .size.family, start: (.start * .size.vcpus), peak: (.peak * .size.vcpus)}) as $pools
    | ($pools | group_by(.family) | map({key: .[0].family, start: (map(.start) | add), peak: (map(.peak) | add)}))
      + (if $pools == [] then [] else [{key: "cores", start: ($pools | map(.start) | add), peak: ($pools | map(.peak) | add)}] end)
    | map(select($q[.key] != null) | $q[.key] + {free: ($q[.key].limit - $q[.key].used), start, peak})'
}
