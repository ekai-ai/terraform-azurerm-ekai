# Reflector copies the wildcard TLS secret from the namespace it's created in
# (cert-manager for Let's Encrypt, modules/tls_secret's namespace for the
# client's own certificate) into the app and ArgoCD namespaces, and keeps the
# copies in sync when the source changes (a renewal). Every TLS source needs
# it, so it's its own module rather than part of modules/cert-manager, where
# it used to live (see the moved block in modules/platform).
resource "helm_release" "reflector" {
  name       = "reflector"
  namespace  = "kube-system"
  repository = "https://emberstack.github.io/helm-charts"
  chart      = "reflector"
  version    = var.chart_version
}
