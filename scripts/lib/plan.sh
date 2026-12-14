# shellcheck shell=bash
# ──────────────────────────────────────────────────────────────────────────────
# scripts/lib/plan.sh — what a saved Terraform plan would destroy that can't
# be put back
#
# self-deploy.sh applies without asking, and a settings change can make
# Terraform replace things whose data doesn't survive that: the database,
# Key Vault and its master secret, the generated passwords and keys, the AKS
# cluster with the Redis/Neo4j volumes on it, the DNS zone the registrar
# delegates to. self-deploy.sh plans first and stops if this prints anything.
#
# Everything else may go: switching tls.source, for one, deletes cert-manager
# and its identity, which is the point of the switch.
# ──────────────────────────────────────────────────────────────────────────────

# plan_destructive_changes <plan file>: one line per resource the plan would
# delete or replace, "address (delete then create)". Run from the directory
# the plan was made in. Prints nothing if there are none.
plan_destructive_changes() {
  terraform show -json "$1" | jq -r '
    ["azurerm_kubernetes_cluster", "azurerm_postgresql_flexible_server",
     "azurerm_postgresql_flexible_server_database", "azurerm_key_vault",
     "azurerm_key_vault_secret", "azurerm_virtual_network", "azurerm_subnet",
     "azurerm_dns_zone", "azurerm_container_registry", "random_password",
     "random_id"] as $kept
    | .resource_changes[]?
    | select(.change.actions | index("delete"))
    | select(
        (.type as $t | $kept | index($t)) != null
        or (.type == "kubernetes_namespace"
            and (.address | test("module\\.(redis|neo4j)\\.|kubernetes_namespace\\.ekai_app")))
      )
    | "\(.address) (\(.change.actions | join(" then ")))"'
}
