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
        metrics = {
          prometheus = {
            addRoutersLabels = true
            buckets          = "0.1,0.3,1.2,5.0"
          }
        }
      })
    }
  }
}
