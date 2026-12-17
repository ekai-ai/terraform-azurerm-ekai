variable "certificate_source" {
  description = "\"key_vault\" or \"file\" -- the root variable tls.source (Let's Encrypt uses modules/cert-manager instead)."
  type        = string

  validation {
    condition     = contains(["key_vault", "file"], var.certificate_source)
    error_message = "certificate_source must be \"key_vault\" or \"file\"."
  }
}

variable "tls_name" {
  description = "Name of the kubernetes.io/tls secret the ingresses use."
  type        = string
}

variable "namespace" {
  description = "Prefix of the namespace the source secret (and, for key_vault, its ExternalSecret) lives in: <namespace>-file or <namespace>-kv, one per source so a switch between them can't collide. Reflector copies the secret out of it."
  type        = string
  default     = "ekai-tls"
}

variable "target_namespaces" {
  description = "Namespaces reflector copies the secret into: the app namespace and ArgoCD's."
  type        = list(string)
}

# --- file ---
variable "certificate_pem" {
  description = "file only: the certificate, followed by its intermediate certificate(s)."
  type        = string
  default     = null
  sensitive   = true
}

variable "private_key_pem" {
  description = "file only: the certificate's unencrypted private key."
  type        = string
  default     = null
  sensitive   = true
}

# --- key_vault ---
variable "key_vault_id" {
  description = "key_vault only: resource ID of the client's Key Vault."
  type        = string
  default     = null
}

variable "key_vault_certificate_name" {
  description = "key_vault only: name of the certificate in that vault."
  type        = string
  default     = null
}

variable "eso_principal_id" {
  description = "key_vault only: principal ID of ESO's managed identity, granted read on the certificate."
  type        = string
  default     = null
}

variable "tenant_id" {
  description = "key_vault only: Entra tenant of ESO's managed identity. The client's vault must be in the same tenant."
  type        = string
  default     = null
}

variable "eso_namespace" {
  description = "Namespace ESO runs in (modules/external_secrets)."
  type        = string
  default     = "external-secrets"
}

variable "eso_service_account_name" {
  description = "ESO's ServiceAccount, the one federated with ESO's managed identity (modules/key_vault)."
  type        = string
  default     = "external-secrets"
}

variable "cluster_secret_store_name" {
  description = "key_vault only: name of the ClusterSecretStore pointing at the client's vault."
  type        = string
  default     = "client-tls-keyvault"
}
