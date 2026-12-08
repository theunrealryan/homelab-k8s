variable "kubeconfig_path" {
  description = "Path to the kubeconfig file that holds the cluster context."
  type        = string
  default     = "~/.kube/config"
}

variable "kube_context" {
  description = "Kubeconfig context of the target cluster."
  type        = string
  default     = "k3d-homelab"
}

variable "namespace" {
  description = "Namespace for the observability stack."
  type        = string
  default     = "monitoring"
}

variable "grafana_host" {
  description = "Host name routed to Grafana by the Traefik ingress."
  type        = string
  default     = "grafana.localhost"
}

variable "chart_versions" {
  description = "Pinned Helm chart versions."
  type = object({
    kube_prometheus_stack = string
    loki                  = string
    alloy                 = string
  })
  default = {
    kube_prometheus_stack = "94.5.0"
    loki                  = "21.6.6"
    alloy                 = "1.16.0"
  }
}

variable "grafana_admin_password_revision" {
  description = "Bump to generate and store a new Grafana admin password."
  type        = number
  default     = 1
}
