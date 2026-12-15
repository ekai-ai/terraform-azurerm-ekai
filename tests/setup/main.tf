# Test helper: a throwaway self-signed certificate for the tls.source = "file"
# tests, generated at test time so no key is ever committed.
terraform {
  required_version = "~> 1.9"

  required_providers {
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

variable "dns_names" {
  description = "DNS names the self-signed test certificate covers; the first is its common name."
  type        = list(string)
}

variable "validity_period_hours" {
  description = "Validity of the test certificate in hours."
  type        = number
  default     = 8760
}

resource "tls_private_key" "test" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "test" {
  private_key_pem       = tls_private_key.test.private_key_pem
  dns_names             = var.dns_names
  validity_period_hours = var.validity_period_hours
  allowed_uses          = ["digital_signature", "server_auth"]

  subject {
    common_name = var.dns_names[0]
  }
}

output "certificate_pem" {
  value = tls_self_signed_cert.test.cert_pem
}

output "private_key_pem" {
  value     = tls_private_key.test.private_key_pem
  sensitive = true
}
