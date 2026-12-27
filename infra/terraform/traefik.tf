locals {
  traefik_routed_namespaces = ["tasks-dev", "tasks-prod", kubernetes_namespace_v1.monitoring.metadata[0].name]

  traefik_k3s_tolerations = [
    { key = "CriticalAddonsOnly", operator = "Exists" },
    { key = "node-role.kubernetes.io/control-plane", operator = "Exists", effect = "NoSchedule" },
  ]
  traefik_dead_node_tolerations = [
    for condition in ["not-ready", "unreachable"] :
    { key = "node.kubernetes.io/${condition}", operator = "Exists", effect = "NoExecute", tolerationSeconds = 30 }
  ]
}

resource "kubernetes_cluster_role_v1" "traefik_ingress_classes" {
  metadata {
    name = "traefik-ingress-classes"
  }

  rule {
    api_groups = ["networking.k8s.io"]
    resources  = ["ingressclasses"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = [""]
    resources  = ["nodes"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "traefik_ingress_classes" {
  metadata {
    name = "traefik-ingress-classes"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.traefik_ingress_classes.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "traefik"
    namespace = "kube-system"
  }
}

resource "kubernetes_manifest" "traefik_config" {
  manifest = {
    apiVersion = "helm.cattle.io/v1"
    kind       = "HelmChartConfig"
    metadata = {
      name      = "traefik"
      namespace = "kube-system"
    }
    spec = {
      valuesContent = yamlencode({
        rbac = {
          namespaced = true
        }
        providers = {
          kubernetesCRD = {
            namespaces = local.traefik_routed_namespaces
          }
          kubernetesIngress = {
            namespaces = concat(["kube-system"], local.traefik_routed_namespaces)
          }
        }
        additionalArguments = [
          "--providers.kubernetesingress.disableClusterScopeResources=false",
          "--serversTransport.forwardingTimeouts.dialTimeout=1s",
          "--accesslog=true",
          "--accesslog.format=json",
          "--accesslog.filters.statuscodes=429,499,500-599",
          "--accesslog.filters.minduration=300ms",
        ]
        tolerations = concat(local.traefik_k3s_tolerations, local.traefik_dead_node_tolerations)
        metrics = {
          prometheus = {
            addRoutersLabels = true
            buckets          = "0.1,0.3,1.2,5.0"
          }
        }
      })
    }
  }

  depends_on = [kubernetes_cluster_role_binding_v1.traefik_ingress_classes]
}
