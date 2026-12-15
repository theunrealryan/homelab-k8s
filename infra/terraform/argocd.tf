resource "kubernetes_namespace_v1" "argocd" {
  metadata {
    name = "argocd"
    labels = {
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
    }
  }
}

ephemeral "random_password" "argocd_admin" {
  length  = 24
  special = false
}

ephemeral "random_password" "argocd_server_key" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "argocd_admin" {
  metadata {
    name      = "argocd-admin"
    namespace = kubernetes_namespace_v1.argocd.metadata[0].name
  }

  data_wo = {
    password = ephemeral.random_password.argocd_admin.result
  }
  data_wo_revision = var.argocd_admin_password_revision
}

resource "kubernetes_secret_v1" "argocd_secret" {
  metadata {
    name      = "argocd-secret"
    namespace = kubernetes_namespace_v1.argocd.metadata[0].name
    labels = {
      "app.kubernetes.io/name"    = "argocd-secret"
      "app.kubernetes.io/part-of" = "argocd"
    }
  }

  data_wo = {
    "admin.password"      = bcrypt(ephemeral.random_password.argocd_admin.result)
    "admin.passwordMtime" = plantimestamp()
    "server.secretkey"    = ephemeral.random_password.argocd_server_key.result
  }
  data_wo_revision = var.argocd_admin_password_revision
}

resource "helm_release" "argocd" {
  name       = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = var.chart_versions.argo_cd
  namespace  = kubernetes_namespace_v1.argocd.metadata[0].name
  timeout    = 600

  values = [file("${path.module}/values/argo-cd.yaml")]

  depends_on = [
    helm_release.cert_manager,
    helm_release.kube_prometheus_stack,
    kubernetes_secret_v1.argocd_secret,
    kubernetes_role_binding_v1.argocd_controller,
    kubernetes_role_binding_v1.argocd_server,
  ]
}

resource "helm_release" "argocd_apps" {
  name           = "argocd-apps"
  repository     = "https://argoproj.github.io/argo-helm"
  chart          = "argocd-apps"
  version        = var.chart_versions.argocd_apps
  namespace      = kubernetes_namespace_v1.argocd.metadata[0].name
  take_ownership = true

  values = [templatefile("${path.module}/values/argocd-apps.yaml", {
    namespace = kubernetes_namespace_v1.argocd.metadata[0].name
    repo_url  = var.argocd_repo_url
  })]

  depends_on = [helm_release.argocd]
}

locals {
  argocd_managed_namespace = "tasks-prod"
  argocd_managed_resources = {
    ""                      = ["configmaps", "endpoints", "persistentvolumeclaims", "pods", "services"]
    "apps"                  = ["controllerrevisions", "deployments", "replicasets", "statefulsets"]
    "autoscaling"           = ["horizontalpodautoscalers"]
    "batch"                 = ["cronjobs", "jobs"]
    "cert-manager.io"       = ["certificaterequests", "certificates"]
    "discovery.k8s.io"      = ["endpointslices"]
    "monitoring.coreos.com" = ["servicemonitors"]
    "networking.k8s.io"     = ["ingresses", "networkpolicies"]
    "policy"                = ["poddisruptionbudgets"]
    "traefik.io"            = ["ingressroutes", "middlewares"]
  }
  argocd_observed_resources = {
    ""                 = ["endpoints", "pods"]
    "apps"             = ["controllerrevisions", "replicasets"]
    "batch"            = ["jobs"]
    "cert-manager.io"  = ["certificaterequests"]
    "discovery.k8s.io" = ["endpointslices"]
  }
  argocd_applied_resources = {
    for group, resources in local.argocd_managed_resources :
    group => sort(setsubtract(resources, lookup(local.argocd_observed_resources, group, [])))
    if length(setsubtract(resources, lookup(local.argocd_observed_resources, group, []))) > 0
  }
  argocd_undeletable_resources = {
    "" = ["persistentvolumeclaims"]
  }
  argocd_deletable_applied_resources = {
    for group, resources in local.argocd_applied_resources :
    group => sort(setsubtract(resources, lookup(local.argocd_undeletable_resources, group, [])))
    if length(setsubtract(resources, lookup(local.argocd_undeletable_resources, group, []))) > 0
  }
  argocd_deletable_managed_resources = {
    for group, resources in local.argocd_managed_resources :
    group => sort(setsubtract(resources, lookup(local.argocd_undeletable_resources, group, [])))
    if length(setsubtract(resources, lookup(local.argocd_undeletable_resources, group, []))) > 0
  }
  argocd_undeletable_applied_resources = {
    for group, resources in local.argocd_applied_resources :
    group => sort(setintersection(resources, lookup(local.argocd_undeletable_resources, group, [])))
    if length(setintersection(resources, lookup(local.argocd_undeletable_resources, group, []))) > 0
  }
  argocd_undeletable_managed_resources = {
    for group, resources in local.argocd_managed_resources :
    group => sort(setintersection(resources, lookup(local.argocd_undeletable_resources, group, [])))
    if length(setintersection(resources, lookup(local.argocd_undeletable_resources, group, []))) > 0
  }
}

resource "kubernetes_role_v1" "argocd_controller" {
  metadata {
    name      = "argocd-application-controller"
    namespace = local.argocd_managed_namespace
    labels    = { "app.kubernetes.io/managed-by" = "terraform" }
  }

  dynamic "rule" {
    for_each = local.argocd_deletable_applied_resources
    content {
      api_groups = [rule.key]
      resources  = rule.value
      verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
    }
  }

  dynamic "rule" {
    for_each = local.argocd_undeletable_applied_resources
    content {
      api_groups = [rule.key]
      resources  = rule.value
      verbs      = ["get", "list", "watch", "create", "update", "patch"]
    }
  }

  dynamic "rule" {
    for_each = local.argocd_observed_resources
    content {
      api_groups = [rule.key]
      resources  = rule.value
      verbs      = ["get", "list", "watch"]
    }
  }
}

resource "kubernetes_role_binding_v1" "argocd_controller" {
  metadata {
    name      = "argocd-application-controller"
    namespace = local.argocd_managed_namespace
    labels    = { "app.kubernetes.io/managed-by" = "terraform" }
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.argocd_controller.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "argocd-application-controller"
    namespace = kubernetes_namespace_v1.argocd.metadata[0].name
  }
}

resource "kubernetes_role_v1" "argocd_server" {
  metadata {
    name      = "argocd-server"
    namespace = local.argocd_managed_namespace
    labels    = { "app.kubernetes.io/managed-by" = "terraform" }
  }

  dynamic "rule" {
    for_each = local.argocd_deletable_managed_resources
    content {
      api_groups = [rule.key]
      resources  = rule.value
      verbs      = ["get", "patch", "delete"]
    }
  }

  dynamic "rule" {
    for_each = local.argocd_undeletable_managed_resources
    content {
      api_groups = [rule.key]
      resources  = rule.value
      verbs      = ["get", "patch"]
    }
  }

  rule {
    api_groups = [""]
    resources  = ["events"]
    verbs      = ["list"]
  }

  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get"]
  }
}

resource "kubernetes_role_binding_v1" "argocd_server" {
  metadata {
    name      = "argocd-server"
    namespace = local.argocd_managed_namespace
    labels    = { "app.kubernetes.io/managed-by" = "terraform" }
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.argocd_server.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "argocd-server"
    namespace = kubernetes_namespace_v1.argocd.metadata[0].name
  }
}
