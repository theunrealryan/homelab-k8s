resource "kubernetes_namespace_v1" "cert_manager" {
  metadata {
    name = "cert-manager"
    labels = {
      "app.kubernetes.io/managed-by"       = "terraform"
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
    }
  }
}

resource "helm_release" "cert_manager" {
  name       = "cert-manager"
  repository = "https://charts.jetstack.io"
  chart      = "cert-manager"
  version    = var.chart_versions.cert_manager
  namespace  = kubernetes_namespace_v1.cert_manager.metadata[0].name
  timeout    = 600

  values = [file("${path.module}/values/cert-manager.yaml")]

  depends_on = [helm_release.kube_prometheus_stack]
}

resource "helm_release" "homelab_ca" {
  name      = "homelab-ca"
  chart     = "${path.module}/charts/homelab-ca"
  namespace = kubernetes_namespace_v1.cert_manager.metadata[0].name

  values = [yamlencode({ probeNamespace = kubernetes_namespace_v1.monitoring.metadata[0].name })]

  depends_on = [helm_release.cert_manager]
}
