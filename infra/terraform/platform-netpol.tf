locals {
  platform_namespaces = {
    argocd        = kubernetes_namespace_v1.argocd.metadata[0].name
    cert-manager  = kubernetes_namespace_v1.cert_manager.metadata[0].name
    cosign-system = kubernetes_namespace_v1.cosign_system.metadata[0].name
    monitoring    = kubernetes_namespace_v1.monitoring.metadata[0].name
  }

  admission_webhooks = {
    cert-manager-webhook = {
      namespace = kubernetes_namespace_v1.cert_manager.metadata[0].name
      labels    = { "app.kubernetes.io/name" = "webhook", "app.kubernetes.io/instance" = "cert-manager" }
      port      = 10250
    }
    policy-controller-webhook = {
      namespace = kubernetes_namespace_v1.cosign_system.metadata[0].name
      labels    = { "app.kubernetes.io/name" = "policy-controller" }
      port      = 8443
    }
    prometheus-operator-webhook = {
      namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
      labels    = { "app" = "kube-prometheus-stack-operator" }
      port      = 10250
    }
  }
}

resource "kubernetes_network_policy_v1" "platform_default_deny" {
  for_each = local.platform_namespaces

  metadata {
    name      = "default-deny-ingress"
    namespace = each.value
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress"]
  }

  depends_on = [
    kubernetes_network_policy_v1.admission_webhook,
    kubernetes_network_policy_v1.cert_manager_metrics,
    kubernetes_network_policy_v1.monitoring,
    kubernetes_network_policy_v1.grafana,
    helm_release.argocd,
  ]
}

resource "kubernetes_network_policy_v1" "admission_webhook" {
  for_each = local.admission_webhooks

  metadata {
    name      = each.key
    namespace = each.value.namespace
  }

  spec {
    pod_selector {
      match_labels = each.value.labels
    }
    policy_types = ["Ingress"]

    ingress {
      ports {
        port     = each.value.port
        protocol = "TCP"
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "cert_manager_metrics" {
  metadata {
    name      = "metrics-from-prometheus"
    namespace = kubernetes_namespace_v1.cert_manager.metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/instance" = "cert-manager"
      }
    }
    policy_types = ["Ingress"]

    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = kubernetes_namespace_v1.monitoring.metadata[0].name
          }
        }
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "prometheus"
          }
        }
      }
      ports {
        port     = 9402
        protocol = "TCP"
      }
    }
  }
}
