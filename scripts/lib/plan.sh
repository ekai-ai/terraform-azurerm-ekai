# shellcheck shell=bash
# self-deploy.sh applies without asking, so it stops if a plan would delete or
# replace something whose data can't be put back (database, Key Vault secrets,
# generated passwords, the cluster with its volumes, the delegated DNS zone).

# plan_destructive_changes <plan file> [tainted]: one "address (delete then
# create)" line per such resource. Run from the directory the plan was made in.
# Tainted resources are left out, or with "tainted" listed alone: Terraform
# can't tell a create that failed part way (a timeout on the first apply,
# which the retry has to replace) from a `terraform taint` by hand, so
# self-deploy.sh replaces them without --allow-replace but names them first.
plan_destructive_changes() {
  terraform show -json "$1" | jq -r --arg want "${2:-}" '
    ["azurerm_kubernetes_cluster", "azurerm_postgresql_flexible_server",
     "azurerm_postgresql_flexible_server_database", "azurerm_key_vault",
     "azurerm_key_vault_secret", "azurerm_virtual_network", "azurerm_subnet",
     "azurerm_dns_zone", "azurerm_container_registry", "random_password",
     "random_id"] as $kept
    | .resource_changes[]?
    | select(.change.actions | index("delete"))
    | select((.action_reason == "replace_because_tainted") == ($want == "tainted"))
    | select(
        (.type as $t | $kept | index($t)) != null
        or (.type == "kubernetes_namespace"
            and (.address | test("module\\.(redis|neo4j)\\.|kubernetes_namespace\\.ekai_app")))
      )
    | "\(.address) (\(.change.actions | join(" then ")))"'
}
