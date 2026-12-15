locals {
  internet_egress = {
    argocd        = { "app.kubernetes.io/name" = "argocd-repo-server" }
    cosign-system = { "app.kubernetes.io/name" = "policy-controller" }
  }

  private_ranges = ["10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"]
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
