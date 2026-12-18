# shellcheck shell=bash
# Azure Policy assignments that deny the resource types Ekai creates.
# Best-effort: an effect or type list given as an assignment parameter is
# resolved, but other conditions (location, SKU, tags, ...) aren't evaluated,
# so a listed policy may well let the deploy through.

# The resource types a deploy creates, the AKS-managed node resource group's
# included.
POLICY_TYPES='[
  "Microsoft.Resources/subscriptions/resourceGroups",
  "Microsoft.Storage/storageAccounts",
  "Microsoft.ContainerService/managedClusters",
  "Microsoft.ContainerService/managedClusters/agentPools",
  "Microsoft.Compute/virtualMachineScaleSets",
  "Microsoft.Compute/disks",
  "Microsoft.Network/virtualNetworks",
  "Microsoft.Network/virtualNetworks/subnets",
  "Microsoft.Network/networkSecurityGroups",
  "Microsoft.Network/routeTables",
  "Microsoft.Network/loadBalancers",
  "Microsoft.Network/publicIPAddresses",
  "Microsoft.Network/privateDnsZones",
  "Microsoft.Network/privateDnsZones/virtualNetworkLinks",
  "Microsoft.Network/dnsZones",
  "Microsoft.DBforPostgreSQL/flexibleServers",
  "Microsoft.KeyVault/vaults",
  "Microsoft.ContainerRegistry/registries",
  "Microsoft.ManagedIdentity/userAssignedIdentities",
  "Microsoft.OperationalInsights/workspaces",
  "Microsoft.Insights/dataCollectionRules",
  "Microsoft.Insights/diagnosticSettings"
]'

# policy_applicable <assignments file> <subscription> <resource group>: the
# enforced assignments (az policy assignment list
# --disable-scope-strict-match) that cover the subscription or the group.
policy_applicable() {
  jq --arg sub "/subscriptions/$2" --arg rg "/subscriptions/$2/resourceGroups/$3" '
    ($sub | ascii_downcase) as $sub | ($rg | ascii_downcase) as $rg
    | def covers($s): ($s | ascii_downcase) as $s
        | $s == $sub or $s == $rg or ($s | startswith("/providers/microsoft.management/managementgroups/"));
      def excluded: any(.notScopes[]?; ascii_downcase as $n | $rg == $n or ($rg | startswith($n + "/")) or $sub == $n);
    [.[] | select(.enforcementMode != "DoNotEnforce" and covers(.scope) and (excluded | not))]' "$1"
}

# policy_denies <applicable assignments file> <definitions file> <sets file>:
# one row per (assignment, definition) whose effect resolves to deny and that
# may apply to one of POLICY_TYPES, as JSON:
#   {assignment, scope, definition, types}   types: the ones matched, or "any"
# Definitions and sets are arrays as az policy (flat) or the ARM API
# (under .properties) returns them.
policy_denies() {
  jq -n --slurpfile assignments "$1" --slurpfile defs "$2" --slurpfile sets "$3" --argjson types "${POLICY_TYPES}" '
    def props: (.properties // .);
    # "[parameters(\x27name\x27)]" -> name; the quotes are matched as any character.
    def pname: if type == "string" and test("^\\[parameters\\(.[^)]*.\\)\\]$")
      then capture("^\\[parameters\\(.(?<p>[^)]*).\\)\\]$").p else null end;
    # $v, or the value of the parameter it names.
    def resolve($v; $vals; $decl): ($v | pname) as $p
      | if $p == null then $v else ($vals[$p].value // $decl[$p].defaultValue) end;
    def glob($g): ascii_downcase | test("^" + ($g | ascii_downcase | gsub("\\."; "\\.") | gsub("\\*"; ".*")) + "$");
    def as_list: if type == "array" then . elif . == null then [] else [.] end;

    ([$defs[0][]? | {key: (.id | ascii_downcase), value: props}] | from_entries) as $defs
    | ([$sets[0][]? | {key: (.id | ascii_downcase), value: props}] | from_entries) as $sets
    # Each definition an assignment applies, with the values its parameters get.
    | [$assignments[0][]? | . as $a | (.policyDefinitionId | ascii_downcase) as $id
       | if $sets[$id] != null then
           $sets[$id] as $set
           | $set.policyDefinitions[]?
           | {a: $a, def: $defs[.policyDefinitionId | ascii_downcase],
              vals: (.parameters // {} | with_entries(.value = {value: resolve(.value.value; $a.parameters // {}; $set.parameters // {})}))}
         else {a: $a, def: $defs[$id], vals: ($a.parameters // {})} end
       | select(.def != null)]
    | map(. as $x | ($x.def.parameters // {}) as $decl
        | (resolve($x.def.policyRule.then.effect; $x.vals; $decl) // "" | ascii_downcase) as $effect
        | select($effect == "deny")
        | [$x.def.policyRule.if | .. | objects | select((.field? // "" | ascii_downcase) == "type")] as $conds
        | [$conds[] | to_entries[] | select(.key != "field") | {op: (.key | ascii_downcase), v: resolve(.value; $x.vals; $decl)}] as $ops
        | (if $conds == [] or any($ops[]; .op | startswith("not")) then "any"
           else [$types[] | . as $t | select(any($ops[];
                  (.op == "equals" and ((.v // "") | ascii_downcase) == ($t | ascii_downcase))
                  or (.op == "in" and any(.v | as_list | .[]; ascii_downcase == ($t | ascii_downcase)))
                  or (.op == "like" and ($t | glob(.v // ""))))) ]
           end) as $matched
        | select($matched == "any" or $matched != [])
        | {assignment: ($x.a.displayName // $x.a.name), scope: $x.a.scope,
           definition: ($x.def.displayName // "?"), types: $matched})
    | unique'
}
