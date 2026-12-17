resource "kubernetes_namespace" "argocd" {
  metadata {
    name = var.argocd_namespace
  }
}
resource "helm_release" "argocd" {
  name       = "argocd"
  namespace  = kubernetes_namespace.argocd.metadata[0].name
  chart      = "argo-cd"
  repository = "https://argoproj.github.io/argo-helm"
  version    = var.chart_version
  set = [
    {
      name  = "configs.secret.argocdServerAdminPassword"
      value = var.argocd_admin_password_hashed
    },

    {
      name  = "configs.params.server\\.insecure"
      value = "true"
    },

    # The 180s default re-lists every chart tag in the public registry that
    # often (helm_chart_version = "*"); with Image Updater's polling that hit
    # ECR Public's anonymous rate limit.
    {
      name  = "configs.cm.timeout\\.reconciliation"
      value = "600s"
    },

    {
      name  = "server.ingress.enabled"
      value = "true"
    },

    {
      name  = "server.ingress.ingressClassName"
      value = "nginx"
    },

    {
      name  = "server.ingress.hostname"
      value = var.argocd_ingress_host
    },

    # server.ingress.tls always uses a secret named argocd-server-tls;
    # extraTls is the chart's slot for a custom secret name.
    {
      name  = "server.ingress.tls"
      value = "false"
    },

    {
      name  = "server.ingress.extraTls[0].hosts[0]"
      value = var.argocd_ingress_host
    },

    {
      name  = "server.ingress.extraTls[0].secretName"
      value = var.tls_name
    },

    # No cert-manager.io/cluster-issuer annotation: cert-manager would then
    # overwrite the reflected wildcard secret with a single-host cert, and the
    # other Ingresses would fall back to nginx's fake cert.

    {
      name  = "server.ingress.annotations.nginx\\.ingress\\.kubernetes\\.io/rewrite-target"
      value = "/"
    },

    {
      name  = "server.ingress.annotations.nginx\\.ingress\\.kubernetes\\.io/force-ssl-redirect"
      value = "true"
    }
  ]
  depends_on = [kubernetes_namespace.argocd]
}

# Makes a new push to a mutable tag like "latest" trigger a sync, for
# Applications with argocd-image-updater annotations; a no-op for the rest.
resource "helm_release" "argocd_image_updater" {
  name            = "argocd-image-updater"
  namespace       = kubernetes_namespace.argocd.metadata[0].name
  chart           = "argocd-image-updater"
  repository      = "https://argoproj.github.io/argo-helm"
  version         = var.image_updater_chart_version
  timeout         = 1800
  cleanup_on_fail = true

  # The 2m default, with ArgoCD's own chart lookups, hit ECR Public's
  # anonymous rate limit.
  values = [yamlencode({
    extraArgs = ["--interval", "10m"]
  })]

  depends_on = [helm_release.argocd]
}

# ArgoCD creates AppProject/default with a finalizer; managing it here
# destroys it before the Helm uninstall, so the namespace terminates cleanly.
# No force_conflicts: it only does anything with
# server_side_apply, and alekc/kubectl v3 fails the plan if it's set without it.
resource "kubectl_manifest" "argocd_default_project" {
  yaml_body = yamlencode({
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "AppProject"
    metadata = {
      name       = "default"
      namespace  = var.argocd_namespace
      finalizers = []
    }
    spec = {
      sourceRepos              = ["*"]
      destinations             = [{ namespace = "*", server = "https://kubernetes.default.svc" }]
      clusterResourceWhitelist = [{ group = "*", kind = "*" }]
    }
  })
  depends_on = [helm_release.argocd]
}
