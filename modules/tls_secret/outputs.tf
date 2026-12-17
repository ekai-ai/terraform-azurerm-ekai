output "namespace" {
  description = "Namespace holding the source TLS secret that reflector copies."
  value       = kubernetes_namespace.tls.metadata[0].name
}
