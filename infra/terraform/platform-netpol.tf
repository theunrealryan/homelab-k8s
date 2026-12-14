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

  internet_egress = {
    argocd        = { "app.kubernetes.io/name" = "argocd-repo-server" }
    cosign-system = { "app.kubernetes.io/name" = "policy-controller" }
  }

  private_ranges = ["10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"]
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

resource "kubernetes_network_policy_v1" "platform_egress" {
  for_each = local.platform_namespaces

  metadata {
    name      = "egress-cluster"
    namespace = each.value
  }

  spec {
    pod_selector {}
    policy_types = ["Egress"]

    egress {
      to {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "kube-system"
          }
        }
        pod_selector {
          match_labels = {
            "k8s-app" = "kube-dns"
          }
        }
      }
      ports {
        port     = 53
        protocol = "UDP"
      }
      ports {
        port     = 53
        protocol = "TCP"
      }
    }

    egress {
      to {
        ip_block {
          cidr = var.node_cidr
        }
      }
      ports {
        port     = 6443
        protocol = "TCP"
      }
    }

    egress {
      to {
        pod_selector {}
      }
    }
  }

  lifecycle {
    precondition {
      condition = alltrue([
        for ip in local.node_ips : cidrhost(var.node_cidr, 0) == cidrhost("${ip}/${split("/", var.node_cidr)[1]}", 0)
      ])
      error_message = "A node IP is outside var.node_cidr; egress to the API server would be blocked. Fix subnet in cluster/k3d.yaml or node_cidr."
    }
  }
}

data "kubernetes_nodes" "all" {}

locals {
  node_ips = flatten([
    for node in data.kubernetes_nodes.all.nodes : [
      for address in node.status[0].addresses : address.address if address.type == "InternalIP"
    ]
  ])
}

resource "kubernetes_network_policy_v1" "platform_internet_egress" {
  for_each = local.internet_egress

  metadata {
    name      = "egress-internet-https"
    namespace = local.platform_namespaces[each.key]
  }

  spec {
    pod_selector {
      match_labels = each.value
    }
    policy_types = ["Egress"]

    egress {
      to {
        ip_block {
          cidr   = "0.0.0.0/0"
          except = local.private_ranges
        }
      }
      ports {
        port     = 443
        protocol = "TCP"
      }
    }
  }

  depends_on = [kubernetes_network_policy_v1.platform_egress]
}

resource "kubernetes_network_policy_v1" "prometheus_egress" {
  metadata {
    name      = "prometheus-egress"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name" = "prometheus"
      }
    }
    policy_types = ["Egress"]

    egress {
      to {
        namespace_selector {}
      }
    }

    egress {
      to {
        ip_block {
          cidr = var.node_cidr
        }
      }
      ports {
        port     = 9100
        protocol = "TCP"
      }
      ports {
        port     = 10250
        protocol = "TCP"
      }
    }
  }

  depends_on = [kubernetes_network_policy_v1.platform_egress]
}
