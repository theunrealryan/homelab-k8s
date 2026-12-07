resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    name = var.namespace
  }
}

resource "random_password" "grafana_admin" {
  length  = 24
  special = false
}

resource "helm_release" "kube_prometheus_stack" {
  name       = "kube-prometheus-stack"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.chart_versions.kube_prometheus_stack
  namespace  = kubernetes_namespace_v1.monitoring.metadata[0].name
  timeout    = 900

  values = [templatefile("${path.module}/values/kube-prometheus-stack.yaml", {
    grafana_host = var.grafana_host
    loki_url     = "http://loki.${var.namespace}.svc:3100"
  })]

  set_sensitive = [
    {
      name  = "grafana.adminPassword"
      value = random_password.grafana_admin.result
    }
  ]
}

resource "helm_release" "loki" {
  name       = "loki"
  repository = "https://grafana-community.github.io/helm-charts"
  chart      = "loki"
  version    = var.chart_versions.loki
  namespace  = kubernetes_namespace_v1.monitoring.metadata[0].name
  timeout    = 600

  values = [file("${path.module}/values/loki.yaml")]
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

  depends_on = [helm_release.loki]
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
