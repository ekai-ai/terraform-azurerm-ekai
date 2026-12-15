# Copies the wildcard TLS secret into the app and ArgoCD namespaces and keeps
# the copies in sync on renewal. Every TLS source needs it.
resource "helm_release" "reflector" {
  name       = "reflector"
  namespace  = "kube-system"
  repository = "https://emberstack.github.io/helm-charts"
  chart      = "reflector"
  version    = var.chart_version
}
