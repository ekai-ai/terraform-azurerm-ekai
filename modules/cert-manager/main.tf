
resource "kubernetes_namespace" "cert_manager" {
  metadata {
    name = "cert-manager"
  }
}

resource "helm_release" "cert_manager" {
  namespace  = kubernetes_namespace.cert_manager.metadata[0].name
  name       = "cert-manager"
  repository = "https://charts.jetstack.io"
  chart      = "cert-manager"
  version    = var.chart_version

  values = [
    yamlencode({
      installCRDs = true
      serviceAccount = {
        name = "cert-manager"
        annotations = {
          "azure.workload.identity/client-id" = var.client_id
        }
      }
      podLabels = {
        "azure.workload.identity/use" = "true"
      }
    })
  ]
  depends_on = [
    kubernetes_namespace.cert_manager
  ]
}

# API discovery takes ~10-30s to see the chart's new CRDs; without this the
# manifests below fail with "no kind is registered".
resource "time_sleep" "wait_for_crds" {
  create_duration = "30s"

  depends_on = [helm_release.cert_manager]
}

# Both issuers exist so repeated test deploys can use staging and stay under
# Let's Encrypt's production limit (5 duplicate certs/week per domain);
# var.cluster_issuer_name picks one.
resource "kubectl_manifest" "cluster_issuer_staging" {
  depends_on = [
    time_sleep.wait_for_crds
  ]

  yaml_body = <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-staging
spec:
  acme:
    email: ${var.acme_email}
    server: https://acme-staging-v02.api.letsencrypt.org/directory
    privateKeySecretRef:
      name: letsencrypt-staging
    solvers:
    - dns01:
        azureDNS:
          subscriptionID: ${var.subscription_id}
          resourceGroupName: ${var.resource_group_name}
          hostedZoneName: ${var.dns_zone}
          environment: AzurePublicCloud
          managedIdentity:
              clientID: "${var.client_id}"
YAML
}

resource "kubectl_manifest" "cluster_issuer_prod" {
  depends_on = [
    time_sleep.wait_for_crds
  ]

  yaml_body = <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    email: ${var.acme_email}
    server: https://acme-v02.api.letsencrypt.org/directory
    privateKeySecretRef:
      name: letsencrypt-prod
    solvers:
    - dns01:
        azureDNS:
          subscriptionID: ${var.subscription_id}
          resourceGroupName: ${var.resource_group_name}
          hostedZoneName: ${var.dns_zone}
          environment: AzurePublicCloud
          managedIdentity:
              clientID: "${var.client_id}"
YAML
}
resource "kubectl_manifest" "ekai_wildcard_cert" {

  yaml_body  = <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: "${var.tls_name}"
  namespace: cert-manager
spec:
  secretName: "${var.tls_name}"
  issuerRef:
    name: ${var.cluster_issuer_name}
    kind: ClusterIssuer
  dnsNames:
    - "*.${var.dns_zone}"
  secretTemplate:
    annotations:
      reflector.v1.k8s.emberstack.com/reflection-allowed: "true"
      reflector.v1.k8s.emberstack.com/reflection-auto-enabled: "true"
      reflector.v1.k8s.emberstack.com/reflection-auto-namespaces: "${var.namespace},${var.argocd_namespace}"
YAML
  depends_on = [kubectl_manifest.cluster_issuer_staging, kubectl_manifest.cluster_issuer_prod]
}

