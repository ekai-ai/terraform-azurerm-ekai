# terraform-azurerm-ekai

Deploy Ekai into **your own Azure subscription**. One script provisions the
VNet, an AKS cluster, PostgreSQL Flexible Server, in-cluster Redis/Neo4j,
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
- [Terraform](https://developer.hashicorp.com/terraform/install) >= 1.7
- `kubectl`, `jq`, `dig`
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
| `public.ecr.aws` | HTTPS 443 | The `ekai-saas` Helm chart + every app image (with `ecr_mirror` on: the list of chart versions only) |
| `<your ACR>.azurecr.io`, `*.blob.core.windows.net` (or `<your ACR>.<region>.data.azurecr.io` with dedicated data endpoints) | HTTPS 443 | The chart and every app image (`ecr_mirror` on only) |
| `licensing.ekai.ai` | HTTPS 443 | Backend pod's own runtime license checks (not just the installer) |
| `acme-v02.api.letsencrypt.org` | HTTPS 443 | cert-manager's wildcard cert issuance |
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
template.

**Required:** edit `env/<name>.tfvars` and set at minimum `subscription_id`,
`region`, `env_name`, `resource_group_name`, `dns_zone`, `acme_email` —
`self-deploy.sh` won't work with placeholder values. Every variable has an
inline comment; worth a second look before your first deploy:

| Variable | What it controls |
|---|---|
| `subscription_id` | Azure subscription everything is created in |
| `region` | Azure region everything is created in — confirm it supports the availability zones you intend to use (see Troubleshooting) |
| `env_name` | Unique name embedded in every resource this creates — must be unique per deployment |
| `resource_group_name` | Resource group everything lives in — created by `scripts/init-state-backend.sh`, not by this script directly |
| `dns_zone` | Domain this deploys under (`portal.<dns_zone>`, `argocd.<dns_zone>`, ...) |
| `acme_email` | Email for Let's Encrypt certificate notifications — cert-manager's ACME account registration fails without a real one |
| `ecr_mirror` | Mirror Ekai's public image registry into your ACR — on by default, see below |

### Image mirror in your ACR

By default the cluster pulls the `ekai-saas` Helm chart and the Ekai app
images from your own Azure Container Registry (ACR), which mirrors Ekai's
public registry, `public.ecr.aws/s7m9t1b0`. A job in the cluster copies the
registry into your ACR, under
`<your ACR>.azurecr.io/ekai-<env_name>-mirror/`. It runs every 4 hours
(`schedule`, a cron expression in UTC). Each run copies the `latest` app
images again (`image_tags`), and every chart version that your ACR does not
have yet. The ACR fetches the copies itself with `az acr import`. The first
`self-deploy.sh` run waits for one copy to finish.

ArgoCD then installs the chart from your ACR, and ArgoCD Image Updater, which
deploys each new `latest` image, watches your ACR. Both sign in with an ACR
token that can only read the Ekai chart and images. A new Ekai release
reaches the cluster after the next copy, so up to 4 hours later than
without the mirror.

To pull directly from `public.ecr.aws` instead, turn the mirror off:

```hcl
ecr_mirror = {
  enabled = false
}
```

The cluster then needs your ACR (see Network Requirements). It still needs
`public.ecr.aws`, but only to list the chart versions, and your ACR must be
able to reach `public.ecr.aws` itself.

Full reference (every variable, every default): [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-azurerm-ekai/blob/main/ARCHITECTURE.md),
`variables.tf` and `cicd/variables.tf`.

```bash
./scripts/self-deploy.sh <name>
```

The argument to `self-deploy.sh` must match the tfvars filename in `env/`
(without `.tfvars`) — i.e. whatever you named the copy above. Use a real,
unique `env_name` value if you're deploying more than once — every Azure
resource this creates embeds `env_name` in its name, so re-running with the
same value modifies the *same* infrastructure rather than creating a second
one.

`self-deploy.sh` registers the required Azure resource providers, creates
the resource group, creates the scoped deployer Service Principal Terraform
needs, initializes the Terraform state backend, then runs both `terraform
apply` commands for you after one confirmation (it creates real, billable
Azure resources).

## After a successful deploy

Check the ArgoCD URL/password, Azure DNS nameservers, portal URL,
and Key Vault name:

```bash
terraform output -C examples/self-deploy/root
terraform output -C examples/self-deploy/cicd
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

## Tearing down

```bash
./scripts/self-deploy-destroy.sh <name>
```

Destroys everything this created, with confirmation prompts at each
destructive stage. Safe to re-run if it fails partway (it retries once
automatically on the first failure).

**Lost `env/<name>.tfvars`?** `self-deploy-destroy.sh` notices it's missing,
asks for the Azure region it was deployed into, and rebuilds it (and its
backend config files) straight from the Terraform state storage account
before continuing — as long as that storage account still exists, nothing
is actually lost. Run `./scripts/recover-tfvars.sh <name> <region>` directly
instead if you want to check the recovered values (with a `terraform plan`)
before trusting them with a destroy.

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
smaller or trial subscriptions). Set `zones = ["1"]` (or whichever zone
numbers `az vm list-skus --location <region> --query "[?name=='<vm_size>'].locationInfo[].zones" -o tsv`
actually reports) in that env's tfvars, and `enable_ha = false` — Azure
Postgres Flexible Server's zone-redundant HA needs 2+ zones.

**`InsufficientVCPUQuota` / cluster-autoscaler stuck in `Backoff` with
`exceeding approved Total Regional Cores quota`** — a subscription-wide
vCPU cap, not specific to any one region (the same limit applies across all
regions on a given subscription — switching region does not help). Request
a quota increase for "Total Regional vCPUs" in the Azure Portal (often
auto-approved within minutes on a pay-as-you-go subscription), or lower
`app_vm_size`/`vm_size` and raise `app_node_pool_max_count` in that env's
tfvars so more, smaller nodes fit in the existing budget.

**`context deadline exceeded` / `TLS handshake timeout` on the first
Helm releases (`nginx_ingress`, `argocd`, ...) right after a fresh
AKS cluster comes up** — a brief, non-deterministic window where
`azurerm_kubernetes_cluster` reports `Succeeded` but the API server can't
yet reliably answer heavy calls (Helm's pre-install schema discovery is one).
Already worked around in code (`time_sleep.wait_for_aks_api_propagation`,
`modules/cluster/main.tf`) — if it still happens, the Helm release is often
left in `failed` status, which blocks a retry's fresh install with "cannot
re-use a name that is still in use." Clear it first:

```bash
helm uninstall <name> -n <namespace>   # e.g. argocd -n argocd
```

then re-run `self-deploy.sh`.

**"Insufficient privileges to complete the operation" partway through
`self-deploy.sh`/`self-deploy-destroy.sh`** — your local `az` CLI is almost
always still authenticated as a *previous* run's scoped deployer Service
Principal (it only has `Owner` on that one run's resource group, nothing
else — `az login --service-principal` persists across separate script
invocations). Check with `az account show --query user.type` — if it says
`servicePrincipal` instead of `user`, run `az login` with your own admin
account and retry. `self-deploy.sh` fails fast with this exact diagnosis at
startup; `self-deploy-destroy.sh`'s optional service-principal-deletion step
does the same.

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

**`Error acquiring the state lock`** — a previous apply/destroy crashed or
got interrupted after taking the lock but before releasing it (the state
file itself may already be fully up to date). Confirm nothing is actually
still running, then `terraform force-unlock <lock ID>` (the ID is printed
in the error) from whichever directory the error came from.

**Lost `env/<name>.tfvars`** — see `./scripts/recover-tfvars.sh` under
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
