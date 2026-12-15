# kubectl isn't in the hashicorp namespace; without this Terraform looks for hashicorp/kubectl.
terraform {
  required_version = "~> 1.9"

  required_providers {
    kubectl = {
      source  = "alekc/kubectl"
      version = "~> 3.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.1.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.0"
    }
  }
}
