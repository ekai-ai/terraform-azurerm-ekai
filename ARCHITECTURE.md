# Architecture

For how to actually deploy this, see [README.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/README.md). This doc
covers how the repo is structured and why, for anyone modifying it or
consuming it a different way than `self-deploy.sh`.

## Why 2 Terraform applies, not 1

This repo has 2 layers:

- **The modules** — the repo root (this directory) and `cicd/` are plain,
  reusable Terraform modules: no `backend` block, nothing applied directly.
  The repo root wires up the `bootstrap`, `cluster`, and `platform`
  submodules into one apply's worth of resources; `cicd/` wires up
  `modules/cicd` (ExternalSecrets, the shared app identity, and the ArgoCD
  Application that actually deploys the app).
- **The root configs** — `examples/self-deploy/root/` and
  `examples/self-deploy/cicd/` are the actual state-holding configs that
  call those two modules and get applied. `examples/self-deploy/cicd/`
  reads `examples/self-deploy/root/`'s state via `terraform_remote_state`.

Why 2 applies and not 1: the ArgoCD Terraform provider's `password` field
has to be a value Terraform already knows *before* it starts applying — it
can't be a same-apply resource's computed attribute (unlike the
kubernetes/helm/kubectl providers, whose auth can safely be configured from
AKS's own same-apply `client_certificate`/`client_key` outputs). The root
config generates that password; `cicd/` has to run afterward, as its own
apply, to read it back safely. See `cicd/main.tf`'s header comment for the
full explanation.

Unlike the original `devops/azure-terraform` this was ported from (4
separate layers — `01-bootstrap`/`02-cluster`/`03-platform`/`04-cicd`, each
its own state), `bootstrap`+`cluster`+`platform` are combined into this one
apply. That's possible because self-service generates everything itself
(Key Vault, DB credentials, ArgoCD credentials) in the same apply that needs
them — the original 4-layer split existed to let a human pre-seed a
master Key Vault secret between layers, which self-service has no reason to
do.

## Manual deploy (without self-deploy.sh)

```bash
./scripts/init-state-backend.sh <name>

cd examples/self-deploy/root
terraform init -backend-config=../../../env/backend-<name>.tfbackend
terraform apply -var-file=../../../env/<name>.tfvars

cd ../cicd
terraform init -backend-config=../../../env/backend-<name>-cicd.tfbackend
terraform apply -var-file=../../../env/<name>.tfvars
```

(`env/<name>.tfvars.json` instead, if that's where your settings are.)

To destroy manually: `terraform destroy` in `examples/self-deploy/cicd/`
first (it needs the cluster/ArgoCD from the root apply still live to clean
up against), then in `examples/self-deploy/root/`.

## Using this as a Terraform Registry module

The repo root and `cicd/` are structured as ordinary Terraform modules, and
this repo is already connected to the Terraform Registry:
[registry.terraform.io/modules/ekai-ai/ekai/azurerm](https://registry.terraform.io/modules/ekai-ai/ekai/azurerm).
**The published version can lag behind `main`** — publishing a new one
needs a new semver tag pushed (`git tag vX.Y.Z && git push origin vX.Y.Z`),
a separate manual step from merging to `main`; check the Registry page's
"Published" date/version against this repo's own commit history before
assuming it's current. You can consume it directly instead of using
`examples/self-deploy/`:

```hcl
module "infra" {
  source  = "registry.terraform.io/ekai-ai/ekai/azurerm"
  version = "~> 0.1"

  subscription_id = "00000000-0000-0000-0000-000000000000"
  region          = "northeurope"
  env_name        = "<your-name>"
  # ...every variable in variables.tf
}

module "cicd" {
  source  = "registry.terraform.io/ekai-ai/ekai/azurerm//cicd"
  version = "~> 0.1"
  # ...every variable in cicd/variables.tf, plus the values module.infra
  # exports that cicd needs (see examples/self-deploy/cicd/main.tf for
  # exactly which — with a registry module you'd normally wire these with
  # module.infra.X directly if both modules live in the same config, instead
  # of examples/self-deploy's terraform_remote_state indirection, which only
  # exists because self-deploy.sh's 2-apply split needs an actual state
  # boundary between them)
}
```

`examples/self-deploy/` is the reference implementation of exactly this
pattern (plus the backend/provider wiring a real deployment needs) — read it
before writing your own. Note that `provider "azurerm"/"kubernetes"/etc.`
are configured *inside* root/cicd themselves (not left for the consumer to
supply) — a registry consumer can't override provider configuration via
`providers = {}`.

## Layout

```
main.tf / variables.tf / outputs.tf / providers.tf   # "infra" module (bootstrap+cluster+platform) — no backend, not applied directly
cicd/
  main.tf / variables.tf / outputs.tf / providers.tf  # "cicd" module — no backend, not applied directly
examples/self-deploy/
  root/    # actual root config wrapping the "infra" module — backend + required_providers + module "infra" { source = "../../.." }
  cicd/    # actual root config wrapping the "cicd" module — backend + required_providers + module "cicd" { source = "../../../cicd" }
modules/
  bootstrap/        # DNS zone
  cluster/          # VNet, AKS, PostgreSQL Flexible Server, Key Vault (+ ESO/cert-manager UAMIs), ACR
  platform/         # wires nginx-ingress, cert-manager or tls_secret, reflector, external_secrets (ESO controller), redis, neo4j, argocd, reloader together
  cert-manager/     # Let's Encrypt: cert-manager Helm release, ClusterIssuers (DNS-01 via Azure DNS, UAMI-authenticated), wildcard Certificate
  tls_secret/       # the client's own certificate: from their Key Vault (ESO) or from files
  reflector/        # copies the wildcard TLS secret into the app and ArgoCD namespaces
  cicd/             # ExternalSecret (app secret sync), the shared app Workload Identity, wires microservices_CD + github_action
  microservices_CD/ # the ArgoCD Application that deploys the ekai-saas chart, wildcard DNS A record
  key_vault/        # Key Vault resource + RBAC + ESO/cert-manager federated identities — see its own header for why UAMI, not an Entra app
  app_workload_identity/   # per-service Workload Identity (UAMI + federated credential), wired by cicd/
  <shared low-level modules used by the above: vnet, aks, log_analytics, postgresql_server, acr, redis, neo4j, argocd, reloader, nginx_ingress, external_secrets, github_action>
env/
  customer.tfvars   # template — copy and fill in; shared by both applies (env/<name>.tfvars.json works the same)
scripts/
  self-deploy.sh            # resource-provider registration + SP setup + both terraform applies, guided
  self-deploy-destroy.sh     # both terraform destroys + optional cleanup
  preflight.sh               # read-only checks (settings, login, roles, Entra app, providers, zones, quota, policy, network, certificate), run first by self-deploy.sh
  init-state-backend.sh      # creates the Terraform state storage account + both backend configs
  lib/config.sh              # reads env/<name>.tfvars(.json) through `terraform console`: defaults and validations included
  lib/checks.sh              # the ✓ / ⚠ / ✗ lines preflight.sh and self-deploy.sh print
  lib/tls.sh                 # certificate checks shared by preflight.sh and self-deploy.sh
  lib/plan.sh                # what a saved plan would destroy that can't be put back; self-deploy.sh stops on it
  lib/azure.sh               # role grants, custom roles, the resource group's mode; shared by the scripts
  lib/net.sh                 # IPv4 range overlap, for preflight.sh's network checks
  lib/zones.sh               # the zones the subscription can use per VM size / PostgreSQL SKU; the fix self-deploy.sh offers
  lib/quota.sh               # vCPU quota the node pools need, per VM family and in total
  lib/policy.sh              # Azure Policy assignments whose deny effect may hit what the deploy creates
tests/              # `terraform test` -- every tls.source and the network settings, with mocked providers
```

## TLS certificate sources

`var.tls.source` picks where the wildcard certificate comes from. All three
end in the same place: one `kubernetes.io/tls` secret named `tls_name`,
which reflector (`modules/reflector`) copies into the app namespace and
ArgoCD's, where the ingresses use it.

- `letsencrypt` (default) — `modules/cert-manager` issues and renews it in
  the `cert-manager` namespace, solving DNS-01 on the Azure DNS zone with its
  own managed identity (DNS Zone Contributor on the zone).
- `key_vault` — `modules/tls_secret` creates an ExternalSecret in the
  `ekai-tls-kv` namespace that ESO syncs from the client's vault every hour. ESO
  uses its existing managed identity, granted Key Vault Secrets User on that
  one certificate's secret (a certificate's private key is served from the
  secret of the same name). The ClusterSecretStore for that vault can only be
  used from `ekai-tls-kv`. The templates handle both of Key Vault's certificate
  content types, PKCS#12 and PEM.
- `file` — `modules/tls_secret` writes the PEM it's given into the
  `ekai-tls-file` namespace. The private key is in Terraform state, like the
  database password already is.
- Each source has its own namespace because both write a secret with the same
  name: switching between them replaces the namespace, so the old secret is
  gone before the new one is written. Reflector moves its copies over.

The source secret can't be written straight into the app namespace: that
namespace is created by the cicd apply, after this one. With `key_vault` or
`file`, neither cert-manager nor its managed identity is created.

Granting ESO read access in the client's vault needs rights there that the
deployer SP (Owner on its own resource group) doesn't have. `self-deploy.sh`,
running as the admin, delegates exactly that: Role Based Access Control
Administrator on the one certificate, with a condition allowing only Key
Vault Secrets User assignments. Terraform then creates and later destroys
ESO's role assignment like any other resource. See
[PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md).

## Your own VNet

With `var.network.vnet_id` set, `modules/vnet` creates no VNet: every
resource of its own VNet is counted on `existing == null` (`moved.tf` keeps
existing installs' addresses), and a data source reads the client's VNet
instead. With `aks_subnet_id`/`postgres_subnet_id` data sources read two of
its subnets; with `aks_subnet_cidr`/`postgres_subnet_cidr` it creates two
there (`client_aks`, `client_postgres`, in the VNet's resource group, with a
precondition that each range is inside the VNet), which destroy removes
with the env. Its outputs are the same every way, so `modules/aks` and
`modules/postgresql_server` don't need to know which it is. The database's
private DNS zone is linked to whichever VNet it is.

With `var.network.postgres_private_dns_zone_id` too, `modules/postgresql_server`
creates neither the zone nor its VNet link (both counted on the setting,
with `moved` blocks for existing installs) and gives the server the client's
zone. Linking that zone, or forwarding to it, is the client's; `preflight.sh`
checks it. A central zone usually sits in a hub that hub-and-spoke policies
keep spokes from creating zones in, which is why the setting exists. The
server's `private_dns_zone_id` updates in place (azurerm 4.9), so switching
between the two on an existing install doesn't recreate the database.

In the client's subnet the cluster runs as a user-assigned identity with
Network Contributor on that subnet, granted a minute before the cluster is
created: the order Microsoft documents for a VNet AKS doesn't own. In a
VNet this repo creates, the cluster keeps its system-assigned identity.

What's checked, and where:

- variable validations: well-formed IDs, both subnets in the VNet and
  different — or two ranges that are network addresses, don't overlap, and
  PostgreSQL's a /28 or bigger, never a mix —, the VNet in `subscription_id`, `dns_service_ip` inside
  `service_cidr`, an overlay `pod_cidr` apart from `service_cidr`.
- `modules/vnet`: the VNet is in `region` (postcondition); created subnets'
  ranges inside the VNet (preconditions); a warning for custom DNS servers
  (`check`).
- `modules/aks` preconditions: the service and pod ranges against the VNet's
  address space and the ranges AKS reserves; the client's subnet against the
  node pools' maximum plus upgrade surge, 31 addresses per node with classic
  Azure CNI.
- `scripts/preflight.sh`, before anything is created: the same ranges and
  sizes, plus what Terraform can't see — free addresses, delegations, a
  network security group or default route on the AKS subnet, peered ranges;
  for created subnets, that their ranges overlap no existing subnet (and on
  a re-run, that they still match the subnets created).

Changing the plugin mode or the ranges later replaces the cluster, which
`lib/plan.sh` stops; they're settings for a new install.

The VNet has to be in the deployment's subscription because the data
sources read through the one `azurerm` provider configuration. A VNet in
another subscription would need a second, aliased provider through every
layer.

With the VNet in another resource group, `self-deploy.sh` gives the
deployer SP a custom role with read and join on the VNet, and Role Based
Access Control Administrator on the AKS subnet with a condition allowing
only Network Contributor — the same pattern as the Key Vault certificate.
See [PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md).

## The resource group

Terraform never creates or changes the resource group; the scripts do, and
they decide what the deployer SP may do in it (`resource_group_mode` in
`scripts/lib/azure.sh`):

- **new**: `self-deploy.sh` creates it, tagged `ekai-managed=<env_name>`.
  The tag is the only thing that marks a group as made by these scripts, and
  for which env. It's never added to a group that already existed.
- **ours / rerun**: tagged with this env, or holding its state storage
  account (an install from before the tag).
- **empty**: someone created it for this env. Used like a new one, untagged.
- **shared**: it holds other resources, another env's included.
  `preflight.sh` stops unless
  `shared_resource_group = true`. With it set, the SP gets the "Ekai deployer"
  custom role (the resource types Terraform creates) and Role Based Access
  Control Administrator limited to the six roles Terraform assigns, instead
  of Owner.

`self-deploy-destroy.sh` never offers to delete a shared group, or one still
holding another env's state storage account. Otherwise it offers the whole
group when it's tagged with this env (listing what's left in it), or when
nothing but the state storage account is left in it.

`shared_resource_group` is declared only in `examples/self-deploy/root`:
it's a setting for the scripts, which read the settings through that
config, and Terraform itself never uses it.

## Why a User-Assigned Managed Identity, not an Entra app registration

ESO's and cert-manager's workload identities (`modules/key_vault`,
`modules/cluster`) are plain `azurerm_user_assigned_identity` +
`azurerm_federated_identity_credential` resources — not an
`azuread_application`/`azuread_service_principal` pair, which is what the
equivalent AKS Workload Identity setup more commonly looks like elsewhere.
This is a deliberate choice for a customer-facing self-service repo: a UAMI
is a plain ARM resource needing only Azure RBAC (the deployer SP's
resource-group `Owner`, already required for everything else this repo
creates) — it asks nothing of the customer's Entra ID tenant. An Entra app
registration would additionally need either the customer's tenant to allow
self-service app registration (a default Entra setting some organizations
turn off) or an explicit Entra directory role grant — a meaningfully bigger,
compliance-sensitive ask for a SaaS install script to make of a new
customer's identity tenant. See `modules/key_vault/main.tf`'s header for the
full reasoning, including why this specifically fails for an app-only
(service-principal) caller even when the app registration setting is
otherwise permissive.

## Known Azure-specific operational realities

- **KEDA is not Helm-installed here**, unlike `terraform-aws-ekai`/
  `terraform-google-ekai`'s platform modules. AKS already runs KEDA as a
  native managed add-on whenever `workload_autoscaler_profile.keda_enabled =
  true` is set on the cluster (`modules/aks/main.tf`). A second,
  separately-Helm-installed KEDA collides with AKS's own `aks-managed-keda`
  release over cluster-scoped CRDs and fails outright — confirmed live.
  EKS/GKE have no equivalent native integration, which is why those two
  self-service distributions install it themselves.
- **Availability zones and regional vCPU quota are subscription-specific,
  not universal.** Not every region/subscription combination offers all
  three zones for every VM size, and vCPU quota (especially on newer or
  trial subscriptions) can be tight enough that even the modest default
  node counts don't fit. Both fail the apply with a clear Azure error
  (`AvailabilityZoneNotSupported`, `InsufficientVCPUQuota`) rather than
  silently degrading — see the README's Troubleshooting section for the
  tfvars knobs to adjust. `preflight.sh` checks `zones` against the
  subscription's SKU restrictions for both VM sizes and the PostgreSQL SKU
  first, and `self-deploy.sh` offers the fix on a new install. PostgreSQL's
  primary goes in the first of `zones` and its HA standby in the next one
  (`["1", "2", "3"]` gives `1` and `2`, as before). Both are set when the
  server is created: changing `zones` later doesn't move them.
- **A freshly-created AKS control plane can briefly reject heavy calls**
  even after `azurerm_kubernetes_cluster` reports `Succeeded` — Helm's
  pre-install OpenAPI schema discovery is a common trigger. Worked around
  with `time_sleep.wait_for_aks_api_propagation` in `modules/cluster/main.tf`
  (60s, non-deterministic — doesn't reproduce on every apply).
- **Key Vault purge of a soft-deleted vault needs subscription scope,
  never narrower** — `Microsoft.KeyVault/locations/deletedVaults` is a
  region-level collection with no resource-group segment in its ARM ID.
  `purge_vault_on_destroy` (default `false`) keeps the deployer SP's
  footprint to resource-group `Owner` only; opting in grants one narrow
  custom role at subscription scope instead of a broad built-in one — see
  [PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md).

## Scope

Only the self-service path (`cicd_provider = "none"`) is supported in this
distribution. `cicd_provider = "github_actions"` is declared (so the
variable still validates against the same values the internal
`devops/azure-terraform` codebase accepts) but not functional here —
`modules/github_action` and the OIDC/manifest-branch variables it needs
aren't wired up for a self-service deploy.

## Variable reference

Every variable in `variables.tf` and `cicd/variables.tf` — the README's
table only covers the handful worth a second look. `subscription_id`/
`region`/`env_name`/`resource_group_name`/`dns_zone` are declared in both
files identically.

### Identity / shared

| Variable | Default | What it controls |
|---|---|---|
| `subscription_id` | — (required) | Azure subscription ID — same for every submodule |
| `region` | — (required) | Azure region — must match the resource group's region |
| `env_name` | — (required) | Environment slug (e.g. `client1`, `qa`, `prod`) — used in resource names and tags |
| `resource_group_name` | — (required) | Resource group, created by the scripts (not Terraform) if it doesn't exist — see [The resource group](#the-resource-group) |
| `shared_resource_group` | `false` | `examples/self-deploy/root` only, read by the scripts: deploy into a group that holds other resources, with a limited role instead of Owner |
| `dns_zone` | — (required) | DNS zone for this env, e.g. `client1.ekai.ai` |
| `manage_dns_zone` | `true` | `true` → the bootstrap submodule creates the DNS zone; `false` to use an existing one |
| `cicd_provider` | `"none"` | `"none"` (supported) / `"github_actions"` (not functional here) |
| `namespace` | `"ekai-saas"` | Kubernetes namespace where app workloads run |
| `secrets_name` | `null` → `"ekai-<env_name>"` | Master Key Vault secret holding every app env var |
| `key_vault_name` | `null` → derived, truncated to 24 chars | Key Vault name — globally unique within Azure |
| `tls_name` | `null` → `"<env_name>-ekai-wildcard-tls"` | K8s Secret name holding the wildcard TLS cert |
| `tls` | `{ source = "letsencrypt" }` | Where the wildcard cert comes from: `letsencrypt`, `key_vault` (`key_vault_id` + `key_vault_certificate_name`) or `file` (PEM in `tls_certificate`; `examples/self-deploy/root` takes `cert_file`/`key_file` paths instead) — see [TLS certificate sources](#tls-certificate-sources) |
| `tls_certificate` | `null` | `tls.source = "file"` only: `certificate_pem` (the certificate, then its intermediates) and `private_key_pem`. Sensitive |
| `rbac_principal_ids` | `[]` | Extra object IDs granted Key Vault Secrets Officer + DNS Zone Contributor (e.g. break-glass admin access) |
| `purge_vault_on_destroy` | `false` | See [PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md) — leave `false` for real customers |

### Networking / AKS

| Variable | Default | What it controls |
|---|---|---|
| `vnet_cidr` | `"10.0.0.0/16"` | CIDR of the VNet this repo creates — unused with `network.vnet_id` |
| `pub_sub_1_a_cidr` / `pri_sub_1_cidr` / `pri_sub_2_cidr` / `pri_sub_3_cidr` | `/24`, three `/22`s | Public + 3 private subnet CIDRs (AKS in `pri_sub_1`, PostgreSQL in `pri_sub_2`) — unused with `network.vnet_id` |
| `network` | `{}` → a VNet from `vnet_cidr`, Azure CNI | `vnet_id` with `aks_subnet_id` / `postgres_subnet_id` (two of its subnets) or `aks_subnet_cidr` / `postgres_subnet_cidr` (two subnets created in it). `postgres_private_dns_zone_id` (with `vnet_id`): your own private DNS zone for the database. `plugin_mode` (`""` Azure CNI, `"overlay"`), `pod_cidr` (`"10.244.0.0/16"`, overlay only), `service_cidr` (`"10.1.0.0/16"`), `dns_service_ip` (`"10.1.0.10"`). New installs only — see [Your own VNet](#your-own-vnet) |
| `cluster_name` | `null` → `"ekai-saas-aks-<env_name>"` | AKS cluster name |
| `cluster_version` | `null` → AKS's default version at creation | Kubernetes version — later changes are ignored, upgrade AKS itself |
| `sku_tier` | `"Standard"` | AKS pricing tier — `Free` has no uptime SLA |
| `zones` | `["1", "2", "3"]` | Availability zones for both node pools; PostgreSQL's primary takes the first, its standby the next — not every region/subscription supports all three, `preflight.sh` checks them |
| `vm_size` | `"Standard_D2as_v5"` | System node pool VM size |
| `system_node_pool_min_count` / `max_count` | `1` / `3` | System node pool autoscaling range |
| `app_vm_size` | `"Standard_D4as_v5"` | App (user) node pool VM size — needs enough CPU/memory for the whole app stack |
| `app_node_pool_min_count` / `max_count` | `2` / `6` | App node pool autoscaling range |
| `log_analytics_workspace_name` | `null` → `"ekaiaksworkspace-<env_name>"` | Log Analytics workspace name for AKS's `oms_agent` |
| `create_acr` | `true` | `true` → create an ACR + grant AcrPull to the AKS kubelet; `false` → use `existing_acr_name` |
| `existing_acr_name` | `null` | Required when `create_acr = false` |
| `ecr_mirror` | `{ enabled = true, source = "public.ecr.aws/s7m9t1b0", schedule = "0 */4 * * *", image_tags = ["latest"] }` | `enabled = true` → a CronJob (`modules/ecr_mirror`) copies `source` into `<acr>/ekai-<env_name>-mirror/` with `az acr import` on `schedule`: each tag in `image_tags` of every app image, and every `ekai-saas` chart version the ACR does not have yet. The first apply waits for one copy. The pods, ArgoCD (the chart) and Image Updater then use the ACR, ArgoCD and Image Updater with a read-only ACR token. With `create_acr = false` the AKS kubelet also gets AcrPull on the existing ACR. `image_tags` must include `latest`, which Image Updater watches. `cicd` then refuses an `image_tag` outside `image_tags`, and an `existing_image_registry_base_url` or `helm_chart_repo_url` other than `source` |

### PostgreSQL Flexible Server

| Variable | Default | What it controls |
|---|---|---|
| `postgresql_version` | `"15"` | PostgreSQL major version |
| `postgres_flexible_server_sku_name` | `"GP_Standard_D2s_v3"` | Must be General Purpose/Memory Optimized for `enable_ha` to be offered at all — Burstable tiers don't support zone-redundant HA |
| `postgres_flexible_server_storage_mb` | `65536` | Allocated storage, MB |
| `enable_ha` | `true` | Zone-redundant standby — roughly doubles cost; needs 2+ zones (rejected with a single zone) |
| `geo_redundant_backup_enabled` | `true` | Cross-region backup copy — roughly doubles backup storage cost |

### Platform submodule (ingress, cert-manager, ESO, Redis, Neo4j, ArgoCD)

| Variable | Default | What it controls |
|---|---|---|
| `argocd_namespace` | `"argocd"` | ArgoCD's namespace |
| `argocd_admin_password_hashed` | `""` | Bcrypt hash; ignored for self-service (generated directly instead) |
| `acme_email` | `null` — required for Let's Encrypt | Let's Encrypt registration email — ACME account registration fails without a real one. Ignored for your own certificate |
| `cluster_issuer_name` | `"letsencrypt-prod"` | Switch to `"letsencrypt-staging"` in throwaway test envs to avoid the production rate limit (5 duplicate certs/week per domain) |
| `charts` | argo-cd `10.20.6`, argocd-image-updater `1.5.1`, cert-manager `1.14.2`, ingress-nginx `4.15.1`, reflector `10.0.81` | Pinned chart versions (`argo_cd`, `argocd_image_updater`, `cert_manager`, `ingress_nginx`, `reflector`) — an unpinned chart would move to the newest release on the next apply; change one only to upgrade that chart |
| `eso_chart_version` | `"0.10.7"` | External Secrets Operator chart version |
| `redis_namespace` / `redis_chart_version` | `"redis"` / `"24.1.0"` | Redis namespace + Bitnami chart version — always deployed, no toggle (ERD/KEDA need it) |
| `redis_replica_count` | `3` | Redis read-replica pod count |
| `redis_persistence_size` / `redis_storage_class` | `"8Gi"` / `"managed-premium"` | Redis PVC sizing |
| `neo4j_namespace` / `neo4j_chart_version` | `"neo4j"` / `"5.26.0"` | Neo4j namespace + chart version — always deployed, no toggle |
| `neo4j_storage_size` / `neo4j_storage_class` | `"20Gi"` / `null` (AKS's default StorageClass) | Neo4j PVC sizing; the class can't change once the PVC exists |
| `neo4j_memory_request` / `_limit`, `neo4j_cpu_request` / `_limit` | `"2Gi"`/`"4Gi"`, `"500m"`/`"2"` | Neo4j pod sizing |
| `reloader_chart_version` | `"1.2.0"` | Stakater Reloader chart version — restarts pods when K8s Secrets change |
| `secret_value_overrides` | `{}` | Escape hatch to override any individual key in the master Key Vault secret |

### `cicd/variables.tf` — self-service app config

| Variable | Default | What it controls |
|---|---|---|
| `shared_service_account_name` | `"ekai-app-sa"` | ServiceAccount every service runs as — must match the `ekai-saas` chart's `serviceAccountName` |
| `existing_image_registry_base_url` | `null` → `"public.ecr.aws/s7m9t1b0"` | Where container images are pulled from — also the chart's `imageRegistry`. Only with `cicd_provider = "none"`. With `ecr_mirror.enabled`, must be unset or the mirror's `source` |
| `image_tag` | `"latest"` | Image tag deployed — passed through as the chart's `imageTag` |
| `helm_chart_repo_url` | `null` → `"public.ecr.aws/s7m9t1b0/ekai-helm"` | OCI registry the `ekai-saas` chart is published to — bare host+path, no `oci://` prefix. Only with `cicd_provider = "none"`. With `ecr_mirror.enabled`, must be unset or `<source>/ekai-helm` |
| `helm_chart_version` | `"*"` | Chart version — `"*"` auto-tracks latest via ArgoCD, no apply needed per release |
| `ingress_class_name` | `"nginx"` | Ingress controller class |

### `cicd/variables.tf` — not functional in this distribution

Declared (so `cicd_provider` still validates) but inert — `github_owner`,
`manifests_reponame`, `manifests_branch`, `manifests_path`, `cd_repos`,
`registries`, `dockerhub_username`, `dockerhub_token`,
`aws_ecr_access_key_id`, `aws_ecr_secret_access_key`. These back the
`github_actions` CI/CD path, which this distribution doesn't support.
