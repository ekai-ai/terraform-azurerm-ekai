# ──────────────────────────────────────────────────────────────────────────
# tls_secret — the client's own wildcard certificate, used instead of
# modules/cert-manager when tls.source is "key_vault" or "file".
#
# Either way it ends up as one kubernetes.io/tls secret named var.tls_name in
# a namespace of its own per source (<var.namespace>-file or -kv), annotated for reflector to copy into var.target_namespaces
# (the app and ArgoCD namespaces) -- the same shape cert-manager produces for
# Let's Encrypt, so the ingresses don't care which source is in use. The
# secret can't be written straight into the app namespace: that namespace is
# created by the separate cicd apply, after this one.
#
#   key_vault -- ESO syncs the certificate from the client's vault every hour,
#                so a renewal there reaches the cluster without a redeploy.
#                ESO's existing managed identity gets read access to that one
#                certificate only.
#   file      -- Terraform writes the PEM content it was given. Renewing means
#                replacing the files and applying again.
# ──────────────────────────────────────────────────────────────────────────

locals {
  file      = var.certificate_source == "file"
  key_vault = var.certificate_source == "key_vault"

  # One namespace per source. Both sources write a secret named var.tls_name,
  # and ESO's is removed by garbage collection some time after its
  # ExternalSecret: in one shared namespace, switching between file and
  # key_vault would create the new secret while the old one may still be
  # there (AlreadyExists). A new namespace name replaces the namespace
  # instead, old contents first. Reflector moves its copies to the new source.
  source_namespace = "${var.namespace}-${local.file ? "file" : "kv"}"

  reflector_annotations = {
    "reflector.v1.k8s.emberstack.com/reflection-allowed"         = "true"
    "reflector.v1.k8s.emberstack.com/reflection-auto-enabled"    = "true"
    "reflector.v1.k8s.emberstack.com/reflection-auto-namespaces" = join(",", var.target_namespaces)
  }

  # /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.KeyVault/vaults/<name>
  key_vault_name = local.key_vault ? element(split("/", var.key_vault_id), 8) : null
}

resource "kubernetes_namespace" "tls" {
  metadata {
    name = local.source_namespace
  }
}

# ── file ────────────────────────────────────────────────────────────────────
resource "kubernetes_secret" "file" {
  count = local.file ? 1 : 0

  metadata {
    name        = var.tls_name
    namespace   = kubernetes_namespace.tls.metadata[0].name
    annotations = local.reflector_annotations
  }

  type = "kubernetes.io/tls"
  data = {
    "tls.crt" = var.certificate_pem
    "tls.key" = var.private_key_pem
  }

  lifecycle {
    # A precondition rather than a variable validation: preconditions aren't
    # checked on destroy, so a destroy still works after the files are gone.
    precondition {
      condition     = nonsensitive(try(trimspace(var.certificate_pem), "") != "" && try(trimspace(var.private_key_pem), "") != "")
      error_message = "tls.source is \"file\" but the certificate or the private key is empty. With examples/self-deploy, check that tls.cert_file and tls.key_file point at existing files (relative paths are relative to the repo root)."
    }
  }
}

# Warns, without failing the apply, when the certificate expires within 30
# days -- nothing renews a file certificate automatically. The data source
# reads only the first certificate in the PEM, which is the leaf.
data "tls_certificate" "file" {
  count   = local.file && nonsensitive(var.certificate_pem != null) ? 1 : 0
  content = var.certificate_pem
}

check "tls_certificate_expiry" {
  assert {
    condition     = try(timecmp(data.tls_certificate.file[0].certificates[0].not_after, timeadd(plantimestamp(), "720h")) > 0, true)
    error_message = "The certificate in tls.cert_file expires within 30 days (not after ${try(data.tls_certificate.file[0].certificates[0].not_after, "unknown")}). Replace tls.cert_file and tls.key_file with the renewed certificate and apply again."
  }
}

# ── key_vault ───────────────────────────────────────────────────────────────
# A certificate's private key is served from the vault secret of the same
# name, so read access to that one secret is all ESO needs. The deployer
# identity can only create this because scripts/self-deploy.sh delegates it,
# for this role on this certificate only (see PERMISSIONS.md).
resource "azurerm_role_assignment" "eso_client_certificate" {
  count = local.key_vault ? 1 : 0

  scope                = "${var.key_vault_id}/secrets/${var.key_vault_certificate_name}"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = var.eso_principal_id
  # Same as modules/key_vault's ESO grant: the identity is created in this
  # apply and can take 30-60s to show up in Entra.
  skip_service_principal_aad_check = true
}

# Only ExternalSecrets in this module's namespace can use this store, so no other
# workload in the cluster can pull the client's private key through it.
resource "kubectl_manifest" "client_secret_store" {
  count = local.key_vault ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1beta1"
    kind       = "ClusterSecretStore"
    metadata = {
      name = var.cluster_secret_store_name
    }
    spec = {
      conditions = [{
        namespaceSelector = {
          matchLabels = { "kubernetes.io/metadata.name" = kubernetes_namespace.tls.metadata[0].name }
        }
      }]
      provider = {
        azurekv = {
          authType = "WorkloadIdentity"
          vaultUrl = "https://${local.key_vault_name}.vault.azure.net"
          tenantId = var.tenant_id
          serviceAccountRef = {
            name      = var.eso_service_account_name
            namespace = var.eso_namespace
          }
        }
      }
    }
  })
}

# Key Vault stores a certificate's secret as base64 PKCS#12 or as PEM (key
# first, then the certificates), depending on the content type it was
# created with; the templates handle both. pkcs12cert/filterPEM keep every
# certificate (leaf, then chain), so nginx serves the full chain.
resource "kubectl_manifest" "client_certificate" {
  count = local.key_vault ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1beta1"
    kind       = "ExternalSecret"
    metadata = {
      name      = var.tls_name
      namespace = kubernetes_namespace.tls.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = var.cluster_secret_store_name
        kind = "ClusterSecretStore"
      }
      target = {
        name           = var.tls_name
        creationPolicy = "Owner"
        template = {
          type          = "kubernetes.io/tls"
          engineVersion = "v2"
          metadata = {
            annotations = local.reflector_annotations
          }
          data = {
            "tls.crt" = <<-EOT
              {{- $v := .certificate | trim -}}
              {{- if hasPrefix "-----BEGIN" $v -}}
              {{- $v | filterPEM "CERTIFICATE" -}}
              {{- else -}}
              {{- $v | b64dec | pkcs12cert -}}
              {{- end -}}
            EOT
            "tls.key" = <<-EOT
              {{- $v := .certificate | trim -}}
              {{- if hasPrefix "-----BEGIN" $v -}}
              {{- $k := $v | filterPEM "PRIVATE KEY" -}}
              {{- if not $k }}{{ $k = $v | filterPEM "RSA PRIVATE KEY" }}{{ end -}}
              {{- if not $k }}{{ $k = $v | filterPEM "EC PRIVATE KEY" }}{{ end -}}
              {{- $k -}}
              {{- else -}}
              {{- $v | b64dec | pkcs12key -}}
              {{- end -}}
            EOT
          }
        }
      }
      data = [{
        secretKey = "certificate"
        remoteRef = {
          key = "secret/${var.key_vault_certificate_name}"
        }
      }]
    }
  })

  depends_on = [kubectl_manifest.client_secret_store, azurerm_role_assignment.eso_client_certificate]
}
