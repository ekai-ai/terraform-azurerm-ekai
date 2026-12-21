# Permissions

`self-deploy.sh` / `self-deploy-destroy.sh` run as two identities.

## 1. Bootstrapping identity (you — `az login`)

Registers resource providers, creates the resource group + Terraform state
storage account, creates the scoped deployer Service Principal, and grants it
its roles. Never runs `terraform apply` itself. Grant it:

```
Owner                              # subscription scope
```

`preflight.sh` only reads, with nothing beyond what any signed-in user or
Reader has: the region's VM SKU list (`Microsoft.Compute/skus/read`),
PostgreSQL's capabilities
(`Microsoft.DBforPostgreSQL/locations/capabilities/read`), VM usage, resource
providers, Azure Policy assignments and definitions, your own permissions
(`Microsoft.Authorization/permissions` on the subscription and resource
group), and from Microsoft Graph your active Entra roles and the tenant's
"users can register applications" setting. A check it can't read is a ⚠,
not a ✗.

Azure RBAC has no built-in role narrower than Owner that can both create
arbitrary resources (resource group, storage account, resource provider
registration) **and** create role assignments (granting the deployer SP its
Owner-on-one-resource-group, and — only when `purge_vault_on_destroy = true`
— the optional subscription-scoped Key Vault purge role). `Contributor`
cannot create role assignments at all; only `Owner`/`User Access
Administrator` can. `Contributor` + `User Access Administrator` together is
equivalent and works too, if Owner itself is undesirable.

No Entra ID directory role is required for the normal case. `az ad sp
create-for-rbac` (creating the deployer SP) only needs a special Entra role
(e.g. **Application Developer**) if your tenant's default "Users can
register applications" setting has been turned off — by default every Entra
user can register an app and becomes its owner, which is exactly the
delegated, signed-in context this script runs `az login` as (unlike a
service-principal/app-only caller, where that same default setting is NOT
honored — see `modules/key_vault/main.tf`'s header for why ESO's own
identity deliberately avoids an Entra app registration entirely, using a
user-assigned managed identity instead, needing only Azure RBAC).

## 2. Deployer SP (`ekai-terraform-<env>`)

Created by the bootstrapping identity; runs Terraform for everything else.
Auto-granted by `self-deploy.sh` — nothing to configure, reference only:

```
Owner                               # scoped to ONE resource group (this env's)
Storage Blob Data Contributor       # the Terraform state storage account only
```

The state is read and written with Azure AD, not a storage account key (the
account is created with key access off, and it keeps working where Azure
Policy turns keys off), and Owner doesn't include data roles.

`Owner`, not `Contributor`, because this repo's own Terraform creates
`azurerm_role_assignment` resources (Key Vault RBAC, ACR AcrPull, DNS Zone
Contributor, the ESO/cert-manager managed identities' Key Vault role, ...) —
`Contributor` alone cannot create or modify role assignments. No Entra ID
directory role: ESO's and cert-manager's workload identities are plain
user-assigned managed identities (`modules/key_vault`, `modules/cluster`),
not Entra app registrations/service principals.

### In a resource group shared with other things (`shared_resource_group = true`)

Owner on a group that also holds your other resources would let the deployer
do anything to them. So in that case `self-deploy.sh` grants this instead of
Owner (and removes an Owner grant from an earlier run):

```
Ekai deployer (<env>)                     # custom role, scope: the resource group
  Microsoft.Resources/subscriptions/resourceGroups/read
  Microsoft.ContainerService/managedClusters/*
  Microsoft.DBforPostgreSQL/flexibleServers/*
  Microsoft.KeyVault/vaults/*
  Microsoft.ContainerRegistry/registries/*
  Microsoft.ManagedIdentity/userAssignedIdentities/*
  Microsoft.Network/virtualNetworks/*
  Microsoft.Network/routeTables/*
  Microsoft.Network/privateDnsZones/*
  Microsoft.Network/privateDnsOperationResults/*
  Microsoft.Network/privateDnsOperationStatuses/*
  Microsoft.Network/dnsZones/*
  Microsoft.OperationalInsights/workspaces/*
  Microsoft.OperationsManagement/solutions/*
  Microsoft.Insights/dataCollectionRules/*
  Microsoft.Insights/dataCollectionRuleAssociations/*
  Microsoft.Insights/diagnosticSettings/*
  Microsoft.Authorization/locks/read        # these three only with postgres.delete_lock,
  Microsoft.Authorization/locks/write       # or while its lock is still there
  Microsoft.Authorization/locks/delete
Role Based Access Control Administrator   # scope: the resource group
  condition: may only assign or remove Key Vault Secrets User, Key Vault
  Secrets Officer, Network Contributor, DNS Zone Contributor and AcrPull
Storage Blob Data Contributor             # the Terraform state storage account only, as above
```

Each line is a resource type the Terraform applies create, managed whole —
the way Azure's built-in roles are written. The five roles are every role
Terraform assigns. What this can't do is tell Ekai's resources from yours:
the deployer could also change or delete another Key Vault, database or
VNet in the same group — and, with `postgres.delete_lock`, remove other
locks in it. `preflight.sh` lists any such resources before the
deploy. A resource group of its own avoids the question.
`self-deploy-destroy.sh` removes both grants and the custom role. In a
shared group it deletes only the Terraform state storage account, never the
group.

Optional, only when `purge_vault_on_destroy = true` in the target env's
tfvars (internal fast destroy/reapply test loops — never the customer
default, see that variable's description in `variables.tf`):

```
Ekai Key Vault Purge (self-service)  # custom role, subscription scope
  Microsoft.KeyVault/locations/deletedVaults/read
  Microsoft.KeyVault/locations/deletedVaults/purge/action
```

This needs subscription scope, not resource-group scope, because
`Microsoft.KeyVault/locations/deletedVaults` is a region-level collection —
its ARM ID has no resource-group segment anywhere in it, so purge rights can
only ever be granted at subscription scope or higher. Rather than hand the
deployer SP a broad built-in role at that scope, `self-deploy.sh` creates
this two-Action custom role and grants only that.

## Your certificate in Key Vault (`tls.source = "key_vault"`)

The cluster reads the certificate with ESO's managed identity, which needs
**Key Vault Secrets User** on that one certificate's secret (a certificate's
private key is served from the secret of the same name) — nothing else in
the vault. Terraform creates that role assignment, but the deployer SP has no
rights in your vault, so `self-deploy.sh` (as you) first grants it:

```
Role Based Access Control Administrator   # scope: <vault ID>/secrets/<certificate name>
  condition: may only assign or remove Key Vault Secrets User
```

So the deployer SP can grant read access to that certificate and nothing
more — not other roles, not other secrets. For this, your own account needs
Owner or User Access Administrator on the vault; the subscription-scope Owner
from section 1 already covers it when the vault is in the same subscription.
If someone else administers it, `self-deploy.sh` prints the exact command for
them and stops; re-run it once they've run it. Not needed at all with Let's
Encrypt or a certificate file. `self-deploy-destroy.sh` removes the grant after the
destroy (which removes ESO's).

The vault must use the Azure RBAC permission model: role assignments do
nothing in a vault still on access policies. `preflight.sh` checks this, and
that the vault is in the subscription's Entra tenant, before anything is
created.

## Your own VNet (`network.vnet_id`)

AKS runs as its own managed identity, which gets **Network Contributor** on
the AKS subnet: Microsoft's requirement for a cluster in a subnet it doesn't
own. Terraform creates both before the cluster.

When the VNet is in this env's resource group, the deployer SP's Owner there
covers everything. When it's in another one, `self-deploy.sh` (as you)
creates a custom role and grants the deployer SP:

```
Ekai network join (<env>)                 # custom role, scope: the VNet
  Microsoft.Network/virtualNetworks/read
  Microsoft.Network/virtualNetworks/join/action           # link the database's private DNS zone to the VNet
  Microsoft.Network/virtualNetworks/subnets/read
  Microsoft.Network/virtualNetworks/subnets/join/action   # put the AKS nodes and the database in the two subnets
Role Based Access Control Administrator   # scope: the AKS subnet
  condition: may only assign or remove Network Contributor
```

Nothing that changes or deletes anything in your VNet.

With `network.aks_subnet_cidr`/`postgres_subnet_cidr` Terraform creates the
two subnets in your VNet, and deletes them on destroy, so the custom role
also has:

```
  Microsoft.Network/virtualNetworks/subnets/write
  Microsoft.Network/virtualNetworks/subnets/delete
```

and Role Based Access Control Administrator (same condition) is on the VNet:
the AKS subnet doesn't exist yet when it's granted. Azure can't limit either
to the subnets Ekai creates, so they cover every subnet of that VNet; with
two subnets of your own instead, neither is needed.

The custom role can
only be assigned within the VNet's resource group, and creating it needs
Owner or User Access Administrator on that resource group (on the VNet alone
isn't enough); the subscription-scope Owner from section 1 covers it. If
someone else administers the network, `self-deploy.sh` prints the commands
for them and stops; re-run it once they've run them. `self-deploy-destroy.sh`
removes both grants and the custom role after the destroy. The VNet itself
stays.

With your own private DNS zone for the database
(`network.postgres_private_dns_zone_id`) outside this env's resource group,
`self-deploy.sh` also grants the deployer SP:

```
Private DNS Zone Contributor              # scope: that one zone
```

Azure adds the server's record to the zone only for a caller who can manage
it. Granting it needs Owner or User Access Administrator on the zone; if
someone else administers it, `self-deploy.sh` prints the command and stops.
`self-deploy-destroy.sh` removes the grant after the destroy. The zone
stays.

## Where each permission is used

| Permission | Where | Why |
|---|---|---|
| `Owner` (bootstrapping identity, subscription) | `self-deploy.sh` Step 1 | `az provider register` for the resource providers Terraform needs (`Microsoft.ContainerService`, `Microsoft.KeyVault`, `Microsoft.DBforPostgreSQL`, ...) |
| | `self-deploy.sh` Step 2, `init-state-backend.sh` | `az group create` for the env's resource group |
| | `init-state-backend.sh` | `az storage account create` for the Terraform state backend, then `az role assignment create` granting itself `Storage Blob Data Contributor` on that one storage account (the `azurerm` backend authenticates via Azure AD, not an access key). `self-deploy-destroy.sh` grants it the same way to whoever runs it when it restores the settings or has no saved deployer credentials |
| | `self-deploy.sh` Step 3 | `az ad sp create-for-rbac` / `credential reset` for the deployer SP (Entra default setting, not this RBAC role, is what actually gates this — see above) |
| | `self-deploy.sh` Step 3 | `az role assignment create` granting the deployer SP `Owner` on the resource group — or, with `shared_resource_group = true`, `az role definition create` for the Ekai deployer role and the two grants above |
| | `self-deploy.sh` Step 3 (optional) | `az role definition create` + `az role assignment create` for the Key Vault purge role, subscription scope, only when `purge_vault_on_destroy = true` |
| `Owner`/`User Access Administrator` (bootstrapping identity, your certificate's Key Vault) | `self-deploy.sh` Step 3, `self-deploy-destroy.sh` (`tls.source = "key_vault"` only) | granting, and later removing, the deployer SP's conditional Role Based Access Control Administrator on the certificate |
| `Owner`/`User Access Administrator` (bootstrapping identity, your VNet's resource group) | `self-deploy.sh` Step 3, `self-deploy-destroy.sh` (`network.vnet_id` in another resource group only) | creating the Ekai network join role, granting it and the conditional Role Based Access Control Administrator on the AKS subnet to the deployer SP, and later removing all three |
| `Owner` (deployer SP, one resource group) | both Terraform applies (`examples/self-deploy/{root,cicd}`) | everything the repo provisions: VNet, AKS, PostgreSQL, Key Vault + its RBAC, ACR + AcrPull, DNS zone, the UAMIs for ESO/cert-manager, ArgoCD, ... |
| Ekai deployer + conditional Role Based Access Control Administrator (deployer SP, one resource group, instead of Owner) | both Terraform applies (`shared_resource_group = true` only) | the same, limited to the resource types Ekai creates and the roles Terraform assigns |
| `Storage Blob Data Contributor` (deployer SP, state storage account) | both Terraform applies, `self-deploy-destroy.sh` | reading and writing the Terraform state with Azure AD (`use_azuread_auth` in the backend files) |
| Role Based Access Control Administrator, conditional (deployer SP, one certificate, optional) | root Terraform apply/destroy (`tls.source = "key_vault"` only) | creating and removing ESO's Key Vault Secrets User assignment on that certificate |
| Ekai network join (deployer SP, your VNet, optional) | root Terraform apply/destroy (`network.vnet_id` in another resource group only) | reading the VNet and its subnets, placing the AKS nodes and the PostgreSQL server in them, linking the database's private DNS zone; with created subnets, creating and deleting them |
| Role Based Access Control Administrator, conditional (deployer SP, the AKS subnet — or the VNet, with created subnets — optional) | root Terraform apply/destroy (`network.vnet_id` in another resource group only) | creating and removing AKS's Network Contributor on that subnet |
| `Owner`/`User Access Administrator` (bootstrapping identity, your private DNS zone) | `self-deploy.sh` Step 3, `self-deploy-destroy.sh` (`network.postgres_private_dns_zone_id` outside this env's resource group only) | granting, and later removing, the deployer SP's Private DNS Zone Contributor on that zone |
| Private DNS Zone Contributor (deployer SP, your private DNS zone, optional) | root Terraform apply/destroy (`network.postgres_private_dns_zone_id` outside this env's resource group only) | putting the PostgreSQL server's address in that zone |
| Key Vault purge role (deployer SP, subscription, optional) | `terraform destroy` via the `azurerm` provider's `purge_soft_delete_on_destroy` feature flag | purges the soft-deleted vault immediately on destroy instead of leaving it in Azure's normal 7-day soft-delete window |

## Why Owner, not a narrower custom role, for the bootstrapping identity

Unlike AWS/GCP, Azure's RBAC role catalog has no built-in role scoped to
"can create role assignments" without also being `Owner`/`User Access
Administrator`, and no built-in role scoped to just "can register these N
resource providers and create a resource group and a storage account." A
tighter custom role is possible in principle (list the exact `*/write` and
`Microsoft.Authorization/roleAssignments/write` actions this script's `az`
calls actually use), but — unlike AWS's two IAM policies, which `self-
deploy.sh` generates and manages for you — Azure has no equivalent
"create/version a custom role automatically" step in this repo today; it
would need to be hand-authored and kept in sync with this file. Flagged
here rather than silently asking for Owner's full breadth without
explanation.

## `self-deploy-destroy.sh` needs the bootstrapping identity too

Neither script switches your local `az` CLI identity: `self-deploy.sh` keeps
the deployer SP's login in a temporary config directory, and the destroy
script only sets `ARM_*` env vars for Terraform (reusing the deployer SP's
saved credentials when present). `az group delete` and
`az ad sp delete` at the end are plain `az` CLI calls, so they run as
whatever `az login` identity is already active. Run this script logged in
as the same bootstrapping identity as `self-deploy.sh` (`Owner`,
subscription scope) — not as a leftover deployer SP from a previous run
(confirmed live: `az ad sp delete` fails with "Insufficient privileges" in
that case, since a scoped deployer SP has no Entra role, only `Owner` on one
resource group). `az group delete` would still succeed in that case (Owner
on that one resource group is enough), but `az ad sp delete` needs to be the
app's owner or hold an Entra role like Application Administrator — the
bootstrapping identity already has this by virtue of having created the app
in the first place (see the Entra default-setting note above).
