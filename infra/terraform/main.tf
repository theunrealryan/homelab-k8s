resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    name = var.namespace
    labels = {
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
    }
  }
}

resource "kubernetes_namespace_v1" "node_exporter" {
  metadata {
    name = "node-exporter"
    labels = {
      "pod-security.kubernetes.io/enforce" = "privileged"
      "pod-security.kubernetes.io/warn"    = "baseline"
      "pod-security.kubernetes.io/audit"   = "baseline"
    }
  }
}

ephemeral "random_password" "grafana_admin" {
  length  = 24
  special = false
}

resource "kubernetes_secret_v1" "grafana_admin" {
  metadata {
    name      = "grafana-admin"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }

  data_wo = {
    admin-user     = "admin"
    admin-password = ephemeral.random_password.grafana_admin.result
  }
  data_wo_revision = var.grafana_admin_password_revision
}

resource "helm_release" "kube_prometheus_stack" {
  name       = "kube-prometheus-stack"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.chart_versions.kube_prometheus_stack
  namespace  = kubernetes_namespace_v1.monitoring.metadata[0].name
  timeout    = 900

  values = [templatefile("${path.module}/values/kube-prometheus-stack.yaml", {
    grafana_host         = var.grafana_host
    grafana_admin_secret = kubernetes_secret_v1.grafana_admin.metadata[0].name
    loki_url             = "http://loki.${var.namespace}.svc:3100"
    node_exporter_ns     = kubernetes_namespace_v1.node_exporter.metadata[0].name
    grafana_sidecar_role = kubernetes_role_v1.grafana_sidecar.metadata[0].name
  })]
}

resource "kubernetes_role_v1" "grafana_sidecar" {
  metadata {
    name      = "grafana-sidecar"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }

  rule {
    api_groups = [""]
    resources  = ["configmaps"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "helm_release" "loki" {
  name       = "loki"
  repository = "https://grafana-community.github.io/helm-charts"
  chart      = "loki"
  version    = var.chart_versions.loki
  namespace  = kubernetes_namespace_v1.monitoring.metadata[0].name
  timeout    = 600

  values = [file("${path.module}/values/loki.yaml")]

  depends_on = [helm_release.kube_prometheus_stack]
}

resource "helm_release" "alloy" {
  name       = "alloy"
  repository = "https://grafana.github.io/helm-charts"
  chart      = "alloy"
  version    = var.chart_versions.alloy
  namespace  = kubernetes_namespace_v1.monitoring.metadata[0].name

  values = [templatefile("${path.module}/values/alloy.yaml", {
    loki_push_url = "http://loki.${var.namespace}.svc:3100/loki/api/v1/push"
  })]

  depends_on = [helm_release.loki, helm_release.kube_prometheus_stack]
}

resource "kubernetes_config_map_v1" "tasks_api_dashboard" {
  metadata {
    name      = "tasks-api-dashboard"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
    labels = {
      grafana_dashboard = "1"
    }
  }

  data = {
    "tasks-api.json" = file("${path.module}/dashboards/tasks-api.json")
  }
}

locals {
  monitoring_policies = {
    loki               = ["alloy", "grafana", "prometheus", "loki"]
    prometheus         = ["grafana", "prometheus"]
    alertmanager       = ["grafana", "prometheus", "alertmanager"]
    alert-sink         = ["alertmanager"]
    kube-state-metrics = ["prometheus"]
    alloy              = ["prometheus"]
    blackbox-exporter  = ["prometheus"]
  }
}

resource "kubernetes_network_policy_v1" "monitoring" {
  for_each = local.monitoring_policies

  metadata {
    name      = each.key
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name" = each.key
      }
    }
    policy_types = ["Ingress"]

    ingress {
      dynamic "from" {
        for_each = each.value
        content {
          pod_selector {
            match_labels = {
              "app.kubernetes.io/name" = from.value
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "grafana" {
  metadata {
    name      = "grafana"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name" = "grafana"
      }
    }
    policy_types = ["Ingress"]

    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "kube-system"
          }
        }
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "traefik"
          }
        }
      }
      from {
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "prometheus"
          }
        }
      }
    }
  }
}
