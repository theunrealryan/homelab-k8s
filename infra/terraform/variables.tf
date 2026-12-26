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

variable "image_policy_repository" {
  description = "GitHub repository (owner/name) whose ci.yml on main must have built and attested the tasks-api and postgres images."
  type        = string
  default     = "theunrealryan/homelab-k8s"

  validation {
    condition     = can(regex("^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$", var.image_policy_repository))
    error_message = "Use owner/name."
  }
}

variable "chart_versions" {
  description = "Pinned Helm chart versions."
  type = object({
    kube_prometheus_stack = string
    loki                  = string
    alloy                 = string
    argo_cd               = string
    argocd_apps           = string
    cert_manager          = string
    policy_controller     = string
  })
  default = {
    # renovate: datasource=helm depName=kube-prometheus-stack registryUrl=https://prometheus-community.github.io/helm-charts
    kube_prometheus_stack = "96.9.5"
    # renovate: datasource=helm depName=loki registryUrl=https://grafana-community.github.io/helm-charts
    loki = "21.6.6"
    # renovate: datasource=helm depName=alloy registryUrl=https://grafana.github.io/helm-charts
    alloy = "1.16.1"
    # renovate: datasource=helm depName=argo-cd registryUrl=https://argoproj.github.io/argo-helm
    argo_cd = "10.20.13"
    # renovate: datasource=helm depName=argocd-apps registryUrl=https://argoproj.github.io/argo-helm
    argocd_apps = "2.0.10"
    # renovate: datasource=helm depName=cert-manager registryUrl=https://charts.jetstack.io
    cert_manager = "v1.21.4"
    # renovate: datasource=helm depName=policy-controller registryUrl=https://sigstore.github.io/helm-charts
    policy_controller = "0.10.8"
  }
}

variable "grafana_admin_password_revision" {
  description = "Bump this default in a PR to generate and store a new Grafana admin password. A -var override is lost on the next plan, which then rotates the password again."
  type        = number
  default     = 1
}

variable "postgres_backup_password_revisions" {
  description = "Revision of the backup role password per application namespace. Bumping one generates a new password, which then needs scripts/backup-role.sh in that namespace."
  type        = map(number)
  default = {
    tasks-dev  = 1
    tasks-prod = 1
  }
}

variable "postgres_api_password_revisions" {
  description = "Revision of the tasks_app role password per application namespace. Bumping one generates a new password, which then needs scripts/app-role.sh in that namespace and an API restart."
  type        = map(number)
  default = {
    tasks-dev  = 1
    tasks-prod = 1
  }
}

variable "postgres_password_revisions" {
  description = "Postgres password revision per application namespace. The namespaces must exist before apply. Bumping one generates new passwords there, which then need ALTER ROLE (see the Senhas do Postgres section in docs/backup-dr.md)."
  type        = map(number)
  default = {
    tasks-dev  = 1
    tasks-prod = 1
  }
}

variable "argocd_admin_password_revision" {
  description = "Bump to generate a new Argo CD admin password and server key."
  type        = number
  default     = 1
}

variable "argocd_repo_url" {
  description = "Git repository Argo CD reads the prod overlay from."
  type        = string
  default     = "https://github.com/theunrealryan/homelab-k8s.git"

  validation {
    condition     = can(regex("^https://[^/]+/.+\\.git$", var.argocd_repo_url))
    error_message = "Use an https URL ending in .git."
  }
}

variable "alert_sink_image" {
  description = "Image of the webhook receiver that logs Alertmanager notifications. Same Python base as the API, pinned by digest."
  type        = string
  default     = "python:3.13-slim@sha256:608ead88b4be5e5f73e861b3fc7cc07076c9565a907051140a252e4d7be36534"
}

variable "blackbox_exporter_image" {
  description = "Image of the exporter that probes HEAD /ready of tasks-prod through Traefik, pinned by digest."
  type        = string
  # renovate: datasource=docker depName=quay.io/prometheus/blackbox-exporter
  default = "quay.io/prometheus/blackbox-exporter:v0.30.0-distroless@sha256:8287110e9692cd6feeefe6f56b0a4bfd7f0d60177c5c799d0f4196e5dd4dc58d"
}

variable "node_cidr" {
  description = "Docker network of the k3d nodes, fixed by subnet in cluster/k3d.yaml. Platform egress reaches the API server, kubelet and node-exporter here."
  type        = string
  default     = "172.20.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.node_cidr))
    error_message = "Use an IPv4 CIDR such as 172.20.0.0/16."
  }
}
