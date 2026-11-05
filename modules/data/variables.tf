variable "name" {
  description = "Resource name prefix: <project>-<environment>."
  type        = string
}

variable "pod_identity_cluster_name" {
  description = "EKS cluster name, available once the Pod Identity agent runs (associations wait for it)."
  type        = string
}
