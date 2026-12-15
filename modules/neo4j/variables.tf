variable "namespace" {
  description = "Kubernetes namespace Neo4j is installed in."
  type        = string
  default     = "neo4j"
}

variable "chart_version" {
  description = "Neo4j Helm chart version."
  type        = string
  default     = "5.26.0"
}

variable "neo4j_password" {
  description = "Neo4j admin password. Empty generates a random one."
  type        = string
  default     = ""
  sensitive   = true
}

variable "storage_size" {
  description = "Size of the Neo4j data volume (e.g. 20Gi)."
  type        = string
  default     = "20Gi"
}

variable "storage_class" {
  description = "StorageClass for the Neo4j data volume. null uses AKS's default StorageClass. A PVC's class can't change after it's created, so don't set this on an install that already has one."
  type        = string
  default     = null
}

variable "memory_request" {
  description = "Memory request for the Neo4j pod (e.g. 2Gi)."
  type        = string
  default     = "2Gi"
}

variable "memory_limit" {
  description = "Memory limit for the Neo4j pod (e.g. 4Gi)."
  type        = string
  default     = "4Gi"
}

variable "cpu_request" {
  description = "CPU request for the Neo4j pod (e.g. 500m)."
  type        = string
  default     = "500m"
}

variable "cpu_limit" {
  description = "CPU limit for the Neo4j pod (cores, e.g. 2)."
  type        = string
  default     = "2"
}
