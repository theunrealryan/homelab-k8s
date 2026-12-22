resource "kubernetes_namespace_v1" "cosign_system" {
  metadata {
    name = "cosign-system"
    labels = {
      "app.kubernetes.io/managed-by"       = "terraform"
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
    }
  }
}

resource "helm_release" "policy_controller" {
  name       = "policy-controller"
  repository = "https://sigstore.github.io/helm-charts"
  chart      = "policy-controller"
  version    = var.chart_versions.policy_controller
  namespace  = kubernetes_namespace_v1.cosign_system.metadata[0].name
  timeout    = 600

  values = [file("${path.module}/values/policy-controller.yaml")]

  depends_on = [helm_release.kube_prometheus_stack]
}

resource "helm_release" "image_policies" {
  name      = "image-policies"
  chart     = "${path.module}/charts/image-policies"
  namespace = kubernetes_namespace_v1.cosign_system.metadata[0].name

  values = [yamlencode({
    repository = var.image_policy_repository
  })]

  depends_on = [helm_release.policy_controller]
}
