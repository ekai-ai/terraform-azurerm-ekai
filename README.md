# terraform-azurerm-ekai

Deploy Ekai into **your own Azure subscription**. One script provisions the
VNet (or uses yours), an AKS cluster, PostgreSQL Flexible Server, in-cluster Redis/Neo4j,
ArgoCD, and the `ekai-saas` Helm chart — everything needed for a working Ekai
install.

For how this repo is structured internally (why there are 2 Terraform
applies, the module layout), see [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/ARCHITECTURE.md). This
doc only covers deploying it. Prefer consuming it directly as a module
instead of `self-deploy.sh`? See
[Using this as a Terraform Registry module](#using-this-as-a-terraform-registry-module)
below.

## Prerequisites

- [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli),
  authenticated (`az login`) — see [PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md) for
  exactly what this identity needs
- [Terraform](https://developer.hashicorp.com/terraform/install) 1.x, 1.9 or later
- `kubectl`, `jq`, `dig`, `openssl`
- A domain you can either delegate a subdomain of to Azure DNS, or that
  already has an Azure DNS zone

## Network Requirements

Only relevant if your subscription forces egress through a restrictive
firewall (common under an Azure Landing Zone / hub-and-spoke setup). Give
this list to whoever manages that firewall before deploying — otherwise AKS
node pools create successfully but the nodes never finish booting. Running
`self-deploy.sh` from a VM *inside* that same restricted network? Then both
tables below apply to that one firewall, not just the cluster's.

**Machine running `self-deploy.sh`:** `management.azure.com`,
`login.microsoftonline.com`, `github.com`, `raw.githubusercontent.com`,
`codeload.github.com`, `registry.terraform.io`, `releases.hashicorp.com`,
`licensing.ekai.ai`, `*.blob.core.windows.net`, plus the Helm chart repos:
`argoproj.github.io`, `charts.jetstack.io`, `emberstack.github.io`,
`charts.external-secrets.io`, `kubernetes.github.io`, `stakater.github.io`,
`helm.neo4j.com`, `charts.bitnami.com`, `registry-1.docker.io`.

**The AKS cluster (nodes + pods):**

| Destination | Port | Why |
| --- | --- | --- |
| `*.hcp.<region>.azmk8s.io`, `mcr.microsoft.com`, `*.data.mcr.microsoft.com`, `mcr-0001.mcr-msedge.net`, `management.azure.com`, `login.microsoftonline.com`, `packages.microsoft.com`, `acs-mirror.azureedge.net`, `packages.aks.azure.com` | HTTPS 443 | Microsoft's own required minimum for any AKS cluster ([source](https://learn.microsoft.com/en-us/azure/aks/outbound-rules-control-egress)) — confirmed live, node bootstrap fails without these |
| `AzureCloud.<region>` (service tag) | UDP 1194, TCP 9000 | Node ↔ control plane tunnel |
| any (`*`) | UDP 123 | NTP |
| `quay.io`, `ghcr.io`, `registry.k8s.io`, `docker.io` | HTTPS 443 | Container images for ArgoCD/cert-manager, Reflector/External Secrets/Reloader, nginx-ingress, and Redis/Neo4j respectively |
| `public.ecr.aws` | HTTPS 443 | The `ekai-saas` Helm chart + every app image (with `ecr_mirror` on: the list of chart versions and the image digests only) |
| `<your ACR>.azurecr.io`, `*.blob.core.windows.net` (or `<your ACR>.<region>.data.azurecr.io` with dedicated data endpoints) | HTTPS 443 | The chart and every app image (`ecr_mirror` on only) |
| `licensing.ekai.ai` | HTTPS 443 | Backend pod's own runtime license checks (not just the installer) |
| `acme-v02.api.letsencrypt.org` | HTTPS 443 | cert-manager's wildcard cert issuance (Let's Encrypt only) |
| `<your vault>.vault.azure.net` | HTTPS 443 | Reading your certificate (`tls.source = "key_vault"` only) |
| `api.github.com` | HTTPS 443 | GitHub code sync |

Only if you fill in the optional AWS-SES placeholders in the customer
secret: `email.<region>.amazonaws.com` (your own SES credentials) — skip
if you leave those `REPLACE_ME`.

## Deploy

```bash
git clone https://github.com/ekai-ai/terraform-azurerm-ekai.git
cd terraform-azurerm-ekai
cp env/customer.tfvars env/<name>.tfvars
```

`<name>` is your choice (e.g. client name) — it's both the filename and the
argument to `self-deploy.sh` below. Set `env_name` inside the file to the
same value. Don't edit `env/customer.tfvars` directly — it's the shared
template. Deployed with ekai-deployer's `install.sh`? Your settings are
already in `env/<name>.tfvars.json` — same settings, JSON instead of HCL.
The scripts read whichever of the two exists; don't keep both.

**Required:** edit `env/<name>.tfvars` and set at minimum `subscription_id`,
`region`, `env_name`, `resource_group_name`, `dns_zone`, and `acme_email`
unless you bring your own certificate (below) — `self-deploy.sh` checks
them before it creates anything and stops on placeholder values. Every
variable has an inline comment; worth a second look before your first
deploy:

| Variable | What it controls |
|---|---|
| `subscription_id` | Azure subscription everything is created in |
| `region` | Azure region everything is created in — confirm it supports the availability zones you intend to use (see Troubleshooting) |
| `env_name` | Unique name embedded in every resource this creates — must be unique per deployment |
| `resource_group_name` | Resource group everything lives in — created for you if it doesn't exist; see [Resource group](#resource-group) for using one you already have |
| `dns_zone` | Domain this deploys under (`portal.<dns_zone>`, `argocd.<dns_zone>`, ...) |
| `acme_email` | Email for Let's Encrypt certificate notifications — cert-manager's ACME account registration fails without a real one. Not needed with your own certificate |
| `tls` | Where the TLS certificate comes from — Let's Encrypt unless you set it, see below |
| `network` | Your own VNet instead of a new one, and the cluster's internal address ranges — see below |
| `ecr_mirror` | Mirror Ekai's public image registry into your ACR — on by default, see below |

### TLS certificate

By default Let's Encrypt issues and renews a wildcard certificate for
`*.<dns_zone>`. To use your own certificate instead, set `tls` — Let's
Encrypt (cert-manager) then isn't installed at all. The certificate has to
cover `*.<dns_zone>`, or at least every hostname served (`portal`,
`backend`, `erd` and `argocd`, each `.<dns_zone>`).

From your Azure Key Vault — the cluster re-reads it every hour, so when you
renew it in the vault, the new one is picked up without a redeploy:

```hcl
tls = {
  source                     = "key_vault"
  key_vault_id               = "/subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.KeyVault/vaults/<vault>"
  key_vault_certificate_name = "<certificate name>"
}
```

The vault must use the Azure RBAC permission model and be in the same Entra
tenant as the subscription, and the certificate's private key must be
exportable (Key Vault's default). The cluster reaches the vault like any
client: if the vault's firewall is on, allow the cluster's outbound IP; if its
public access is off, the cluster needs a route to its private endpoint.
`preflight.sh` warns about both. `self-deploy.sh` gives the cluster read access to
that one certificate and nothing else in the vault; see
[PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md)
for what that needs from you.

From files — nothing renews these for you: before the certificate expires,
replace the files and re-run `self-deploy.sh`:

```hcl
tls = {
  source    = "file"
  cert_file = "env/<name>-tls/fullchain.pem" # the certificate, then its intermediate certificate(s)
  key_file  = "env/<name>-tls/privkey.pem"   # its private key, unencrypted
}
```

Relative paths are relative to the repo root. Only have a `.pfx`/`.p12`?
ekai-deployer's `install.sh` converts it for you; by hand (add `-legacy` to
each command if OpenSSL 3 rejects an older file):

```bash
openssl pkcs12 -in cert.pfx -clcerts -nokeys -out leaf.pem
openssl pkcs12 -in cert.pfx -cacerts -nokeys -out chain.pem
cat leaf.pem chain.pem > env/<name>-tls/fullchain.pem
openssl pkcs12 -in cert.pfx -nocerts -nodes -out env/<name>-tls/privkey.pem
```

`./scripts/preflight.sh <name>` checks your settings and the certificate —
the key matches, it isn't expired, it covers the hostnames, the chain — and
changes nothing. `self-deploy.sh` runs it first. It prints only warnings (⚠)
and problems (✗) plus a count of the checks that passed;
`PREFLIGHT_VERBOSE=1 ./scripts/preflight.sh <name>` lists every check.

Before anything is created it also checks your az login (your own account,
with MFA), that you can create resources and assign roles on the subscription
(or the resource group), that you can register the deployer's app in Entra,
the resource providers, the vCPU quota for both node pools (to start, and at
their maximum plus upgrade surge), and Azure Policy assignments that deny a
resource type the deploy creates (a warning: their other conditions aren't
evaluated). Each ✗ says what to change; it exits non-zero only on those.

It also checks `zones` against the zones your subscription can actually use
for `vm_size`, `app_vm_size` and the PostgreSQL SKU in `region` — a
subscription can be limited to some of a region's zones. On a new install
`self-deploy.sh` then offers to set `zones` (and `enable_ha = false` when
fewer than two zones are left) in `env/<name>.tfvars.json` for you. Once the
cluster exists it only warns: changing `zones` replaces every node pool.

### Network

By default the deploy creates its own VNet from `vnet_cidr`
(`10.0.0.0/16`). To put the cluster and the database in a VNet you already
have — one peered with your hub network, say — point `network` at it and two
of its subnets:

```hcl
network = {
  vnet_id            = "/subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Network/virtualNetworks/<vnet>"
  aks_subnet_id      = "/subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<aks subnet>"
  postgres_subnet_id = "/subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<postgres subnet>"
}
```

Or let the deploy create the two subnets in your VNet: give two free
ranges of it instead of the subnet IDs.

```hcl
network = {
  vnet_id              = "/subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Network/virtualNetworks/<vnet>"
  aks_subnet_cidr      = "10.50.32.0/22"
  postgres_subnet_cidr = "10.50.36.0/24"
}
```

They're named `<cluster_name>-nodes` and `<cluster_name>-postgres` (the
second delegated to PostgreSQL), and `self-deploy-destroy.sh` deletes them
again; the rest of the VNet is left alone. The installer offers both and
suggests free ranges.

What the VNet needs:

- **Where:** the same subscription and region as the deploy. It can be in
  another resource group.
- **AKS subnet** (existing or created): no delegation, and a free address for every node and —
  with classic Azure CNI, the default — every pod: 31 per node, counted at
  the node pools' maximum plus upgrade surge. The default node counts come
  to 14 nodes and 434 addresses, so a `/23`. Short on addresses? With
  `plugin_mode = "overlay"` pods get addresses from `pod_cidr`, outside the
  VNet, and the subnet only needs one per node.
- **PostgreSQL subnet:** delegated to `Microsoft.DBforPostgreSQL/flexibleServers`,
  at least a `/28`, and nothing else in it. A created one is delegated for you.
- **Ranges for created subnets:** inside the VNet's address space, and
  overlapping none of its subnets.
- **Address ranges:** the cluster's internal service range (`service_cidr`,
  default `10.1.0.0/16`, with `dns_service_ip` in it) and, with overlay,
  `pod_cidr` (default `10.244.0.0/16`) must not overlap the VNet, anything
  peered or connected to it, or the ranges AKS reserves: `169.254.0.0/16`,
  `172.30.0.0/16`, `172.31.0.0/16`, `192.0.2.0/24`.
- **DNS:** the database's hostname is in a private DNS zone linked to the
  VNet. If the VNet uses your own DNS servers, they have to forward
  `*.postgres.database.azure.com` to Azure DNS (`168.63.129.16`).
- **Your own DNS zone (optional):** by default that zone is created in the
  env's resource group. To use one you already have, a central zone in your
  hub say, add `postgres_private_dns_zone_id` to `network`:

  ```hcl
  postgres_private_dns_zone_id = "/subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Network/privateDnsZones/<name>.postgres.database.azure.com"
  ```

  Its name has to end in `.postgres.database.azure.com`. It can be in
  another resource group or subscription; in another subscription,
  `Microsoft.DBforPostgreSQL` has to be registered there too. Nothing is
  created in the zone except the server's record, which Azure adds and
  removes itself, so the zone has to answer inside the VNet already: linked
  to it, or reached through your DNS servers.
- **Traffic:** a network security group on the AKS subnet has to let your
  users reach the ingress load balancer on TCP 80 and 443. Outbound traffic
  through a firewall (a default route to it on the AKS subnet) isn't
  supported yet.

AKS gets its own managed identity with Network Contributor on the AKS
subnet. With the VNet in another resource group, `self-deploy.sh` also lets
the deployer read and join it, and nothing more (with created subnets, also
create and delete subnets in it); with your own DNS zone,
it gets Private DNS Zone Contributor on that zone — see
[PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md).
`preflight.sh` checks all of the above that Azure can show it (not networks
behind a VPN), and `self-deploy-destroy.sh` leaves your VNet and DNS zone
in place (deleting only subnets it created).

The network settings are for a new install: changing them on an existing
one means a new cluster, which `self-deploy.sh` refuses to do.

### Resource group

If `resource_group_name` doesn't exist, `self-deploy.sh` creates it and tags
it `ekai-managed=<env_name>`. An existing group that's empty is used as it is.

An existing group that already holds other resources is refused, unless you
set `shared_resource_group = true`. The deployer then doesn't get Owner on
the group; it gets a role that covers only the resource types Ekai creates
(AKS, PostgreSQL, Key Vault, the container registry, managed identities,
VNets, route tables, DNS zones, Log Analytics), plus the right to assign the
handful of roles Terraform assigns. Azure can't narrow that to the resources
Ekai created, though: the deployer could still change other resources of
those types in the group, and `preflight.sh` lists any it finds. So a group
of its own is the safer choice. See
[PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md)
for the exact role.

`self-deploy-destroy.sh` never deletes a shared group, or one that still
holds another environment's Terraform state. It offers to delete the whole
group when `self-deploy.sh` created it for this environment, listing
anything still in it, or when nothing but the Terraform state storage account
is left in it. Otherwise only the state storage account is deleted.

### Image mirror in your ACR

By default the cluster pulls the `ekai-saas` Helm chart and the Ekai app
images from your own Azure Container Registry (ACR), which mirrors Ekai's
public registry, `public.ecr.aws/s7m9t1b0`. A job in the cluster copies the
registry into your ACR, under
`<your ACR>.azurecr.io/ekai-<env_name>-mirror/`. It runs every 4 hours
(`schedule`, a cron expression in UTC). Each run copies a `latest` app
image again when its digest on `public.ecr.aws` changed (`image_tags`), and
every chart version that your ACR does not have yet. The ACR fetches the
copies itself with `az acr import`. The first `self-deploy.sh` run waits for
one copy to finish. This can take up to an hour, because `public.ecr.aws`
limits how fast the ACR can fetch.

ArgoCD then installs the chart from your ACR, and ArgoCD Image Updater, which
deploys each new `latest` image, watches your ACR. Both sign in with an ACR
token that can only read the Ekai chart and images. A new Ekai release
reaches the cluster after the next copy, so up to 4 hours later than
without the mirror.

With the mirror on, the cluster must be able to reach your ACR (see Network
Requirements). It still needs `public.ecr.aws`, but only to list the chart
versions and read the image digests. Your ACR must be able to reach
`public.ecr.aws` itself.

To pull directly from `public.ecr.aws` instead, turn the mirror off:

```hcl
ecr_mirror = {
  enabled = false
}
```

Full reference (every variable, every default): [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/ARCHITECTURE.md),
`variables.tf` and `cicd/variables.tf`.

```bash
./scripts/self-deploy.sh <name>
```

The argument to `self-deploy.sh` must match the settings filename in `env/`
(without `.tfvars`/`.tfvars.json`) — i.e. whatever you named the copy above. Use a real,
unique `env_name` value if you're deploying more than once — every Azure
resource this creates embeds `env_name` in its name, so re-running with the
same value modifies the *same* infrastructure rather than creating a second
one.

`self-deploy.sh` checks your settings (`preflight.sh`), registers the
required Azure resource providers, creates the resource group, creates the
scoped deployer Service Principal Terraform needs, initializes the Terraform
state backend, then runs both `terraform apply` commands for you after one
confirmation (it creates real, billable Azure resources). It ends by
checking the certificate the ingresses actually serve.

Each apply is planned first. If the plan would delete or replace something
whose data doesn't come back — the database, the Key Vault or its secrets,
the generated passwords, the AKS cluster, the VNet, the DNS zone —
`self-deploy.sh` stops and changes nothing. That usually means a setting was
changed that can only be applied by recreating it; undo it, or re-run with
`--allow-replace` if losing that data really is intended.

The exception is a resource Terraform has marked tainted: it's replaced
without `--allow-replace`, after `self-deploy.sh` lists it. That's usually a
create an earlier run didn't finish, which holds nothing yet. But Terraform
marks a `terraform taint` (or `-replace`) by hand the same way, so tainting
the database or the cluster by hand replaces it on the next run.

The deployer Service Principal's `az` login and the cluster's kubeconfig stay
in temporary files for the run: your own `az login` and `~/.kube/config` are
left as they were.

## After a successful deploy

Check the ArgoCD URL/password, Azure DNS nameservers, portal URL,
and Key Vault name:

```bash
terraform -chdir=examples/self-deploy/root output
terraform -chdir=examples/self-deploy/cicd output
```

To use `kubectl` on the cluster with your own account:

```bash
az aks get-credentials --resource-group <resource_group_name> --name <aks_cluster_name output>
```

## Upgrading an install that still has MinIO

Earlier versions deployed MinIO for file storage; it's gone now. Re-running
`./scripts/self-deploy.sh <name>` on such an install **deletes the `minio`
namespace, its PVCs and their disks** — files stored in MinIO are lost, by
design. The same run also removes the leftover `USE_MINIO=true`, `MINIO_*` and
`EKAI_BUCKET` settings from the app's Key Vault secret (the self-service
secret is created once and never overwritten, so they'd otherwise keep
pointing at the deleted service).

Consuming this as a Terraform module instead of running `self-deploy.sh`? Do
that last part by hand: in the Key Vault secret named by the `secrets_name`
output, delete `MINIO_ENDPOINT_URL`, `MINIO_ACCESS_KEY`,
`MINIO_SECRET_ACCESS_KEY` and `EKAI_BUCKET`, and set `USE_MINIO` to `"false"`.
Non-self-service installs need nothing: every apply rewrites those keys.

## Upgrading an install from before the image mirror

The image mirror is on by default, so the next `./scripts/self-deploy.sh <name>`
moves an existing install to it:

- The run waits until the first copy into your ACR finishes. This can take up
  to an hour.
- The app pods restart, because their images then come from your ACR.
- The cluster needs HTTPS access to `<your ACR>.azurecr.io` and
  `*.blob.core.windows.net`. If your firewall restricts egress, allow both
  before you upgrade. Without them the pods cannot pull their images.

If you set `existing_image_registry_base_url` or `helm_chart_repo_url` to a
registry of your own, the run stops with an error while the mirror is on.

To keep an install on its current registry, set `ecr_mirror = { enabled = false }`
in its settings file before you upgrade.

## Tearing down

```bash
./scripts/self-deploy-destroy.sh <name>
```

Destroys everything this created, with confirmation prompts at each
destructive stage. Safe to re-run if it fails partway (it retries once
automatically on the first failure). Your own VNet, Key Vault and a
resource group you shared stay; see [Resource group](#resource-group) for
when the group itself is deleted.

**Lost `env/`?** `init-state-backend.sh` (run by `self-deploy.sh`) copies
the settings file, and a `tls.source = "file"` certificate, into the state
container under `<env_name>/settings/` on every run. When
`env/<name>.tfvars(.json)` is missing, `self-deploy-destroy.sh` asks for the
`env_name` it was deployed with and restores it,
the certificate and both backend files from there before continuing. Reading
them needs a blob data role on the state account; without one it grants you
Storage Blob Data Contributor there, which takes Owner or User Access
Administrator on it. The
copy is as current as the last `self-deploy.sh` run: re-run it after
editing the settings by hand.

By default, a destroyed Key Vault is left **soft-deleted** for Azure's
normal 7-day window rather than purged immediately — re-running
`self-deploy.sh` with the same `env_name` inside that window reuses the
existing (empty) soft-deleted vault automatically. If you need the vault
name free again sooner (e.g. a fast destroy/reapply test loop), set
`purge_vault_on_destroy = true` in that env's tfvars before destroying — see
the variable's description in `variables.tf` and
[PERMISSIONS.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/PERMISSIONS.md) for the extra subscription-scoped role this
requires. Not something to ask a real customer to grant.

## Troubleshooting

**`AvailabilityZoneNotSupported`** — the target region/subscription
combination doesn't have all three availability zones available (common on
smaller or trial subscriptions). `preflight.sh` catches this before
anything is created and names the zones that work; set `zones` to those in
that env's tfvars (`self-deploy.sh` offers to on a new install), and
`enable_ha = false` if only one is left — PostgreSQL's zone-redundant HA
puts its standby in the second of `zones`. `az vm list-skus --location
<region> --size <vm_size> --all` shows the same: the region's zones are under
`locationInfo`, and the ones your subscription can't use under
`restrictions` (`type` `Zone`).

**`InsufficientVCPUQuota` / cluster-autoscaler stuck in `Backoff` with
`exceeding approved Total Regional Cores quota`** — the subscription's vCPU
cap in that region ("Total Regional vCPUs"), or the cap for one VM family.
Each region has its own: one subscription can have 80 in one region and 10
in another. `preflight.sh` checks both against the node pools before
anything is created. Request a quota increase in the Azure Portal (often
auto-approved within minutes on a pay-as-you-go subscription), pick a region
with more quota for a new install, or lower `app_vm_size`/`vm_size` and
raise `app_node_pool_max_count` in that env's tfvars so more, smaller nodes
fit in the existing budget.

**`context deadline exceeded` / `TLS handshake timeout` on the first
Helm releases (`nginx_ingress`, `argocd`, ...) right after a fresh
AKS cluster comes up** — a brief, non-deterministic window where
`azurerm_kubernetes_cluster` reports `Succeeded` but the API server can't
yet reliably answer heavy calls (Helm's pre-install schema discovery is one).
Already worked around in code (`time_sleep.wait_for_aks_api_propagation`,
`modules/cluster/main.tf`), and `self-deploy.sh` tries an apply that failed
on such a timeout twice more, a minute apart. Before each try it deletes any
Helm install the timeout left unfinished (`pending-install`), which would
otherwise fail the next one with "cannot re-use a name that is still in
use." If that error still comes up (a release left `failed`, or Terraform
run by hand), clear the release yourself:

```bash
helm uninstall <name> -n <namespace>   # e.g. argocd -n argocd
```

then re-run `self-deploy.sh`.

**"Insufficient privileges to complete the operation" partway through
`self-deploy.sh`/`self-deploy-destroy.sh`** — older versions of
`self-deploy.sh` left your `az` CLI logged in as the env's scoped deployer
Service Principal (it only has `Owner` on that one resource group, nothing
else); current ones keep that login in a temporary directory. Check with
`az account show --query user.type` — if it says `servicePrincipal` instead
of `user`, run `az login` with your own admin account and retry.
`self-deploy.sh` fails fast with this exact diagnosis at startup;
`self-deploy-destroy.sh`'s optional service-principal-deletion step does the
same.

**`self-deploy.sh` stops with "this plan would delete or replace things whose
data doesn't come back"** — a setting changed that Azure can only apply by
recreating what's listed: changing the PostgreSQL version, for example,
replaces the server and its data. Nothing was changed. Undo the setting, or
re-run with `--allow-replace` if that's really intended (back up the
database first).

**Let's Encrypt certificate stuck `Ready: False`, even well after deploy
finished** — almost always DNS delegation for a newly-created zone not being
complete yet (`self-deploy.sh` prints the required nameservers and waits up
to 10 minutes, but delegation at your registrar can take longer).
`self-deploy.sh` already retries once in place (clears any stuck ACME Order,
restarts the cert-manager controller) before giving up — if delegation
finishes after that, clear it the same way by hand:

```bash
kubectl delete order -n cert-manager --all
kubectl delete pod -n cert-manager -l app.kubernetes.io/component=controller
```

then check `kubectl get certificate <tls_name output> -n cert-manager`.

**Your Key Vault certificate doesn't reach the cluster** (`tls.source =
"key_vault"`) — `kubectl describe externalsecret <tls_name output> -n
ekai-tls-kv` says why. Usually the vault's firewall blocks the cluster's
outbound IP, or the role assignment `self-deploy.sh` created is still taking
effect (a few minutes; it retries on its own).

**Replacing a certificate you brought as files** — put the new files where
`tls.cert_file`/`tls.key_file` point and re-run `self-deploy.sh`. A Terraform
plan warns once the current one is within 30 days of expiring.

**`Error acquiring the state lock`** — a previous apply/destroy crashed or
got interrupted after taking the lock but before releasing it (the state
file itself may already be fully up to date). Confirm nothing is actually
still running, then `terraform force-unlock <lock ID>` (the ID is printed
in the error) from whichever directory the error came from.

**Lost `env/<name>.tfvars`** — see "Lost `env/`?" under
[Tearing down](#tearing-down).

## Using this as a Terraform Registry module

Already published:
[registry.terraform.io/modules/ekai-ai/ekai/azurerm](https://registry.terraform.io/modules/ekai-ai/ekai/azurerm).
**The published version can lag behind `main`** — publishing a new one
needs its own semver tag pushed, a separate step from merging to `main`;
check the Registry page's version/date against this repo's own commit
history before assuming it's current.

```hcl
module "infra" {
  source  = "registry.terraform.io/ekai-ai/ekai/azurerm"
  version = "~> 0.1"

  subscription_id = "00000000-0000-0000-0000-000000000000"
  region          = "northeurope"
  env_name        = "acme"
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

See [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/ARCHITECTURE.md) for why this is 2 separate applies
and the full module layout.
