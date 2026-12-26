locals {
  alert_sink_labels = { "app.kubernetes.io/name" = "alert-sink" }
}

resource "kubernetes_config_map_v1" "alert_sink" {
  metadata {
    name      = "alert-sink"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
    labels    = local.alert_sink_labels
  }

  data = {
    "sink.py" = file("${path.module}/files/alert-sink.py")
  }
}

resource "kubernetes_deployment_v1" "alert_sink" {
  metadata {
    name      = "alert-sink"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
    labels    = local.alert_sink_labels
  }

  spec {
    replicas = 1

    selector {
      match_labels = local.alert_sink_labels
    }

    template {
      metadata {
        labels = local.alert_sink_labels
        annotations = {
          "checksum/script" = sha256(kubernetes_config_map_v1.alert_sink.data["sink.py"])
        }
      }

      spec {
        automount_service_account_token  = false
        termination_grace_period_seconds = 5

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name    = "sink"
          image   = var.alert_sink_image
          command = ["python", "/app/sink.py"]

          env {
            name  = "PYTHONDONTWRITEBYTECODE"
            value = "1"
          }

          port {
            name           = "http"
            container_port = 8080
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds = 10
          }

          resources {
            requests = {
              cpu    = "5m"
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "app"
            mount_path = "/app"
            read_only  = true
          }
        }

        volume {
          name = "app"
          config_map {
            name = kubernetes_config_map_v1.alert_sink.metadata[0].name
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "alert_sink" {
  metadata {
    name      = "alert-sink"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
    labels    = local.alert_sink_labels
  }

  spec {
    selector = local.alert_sink_labels
    port {
      name        = "http"
      port        = 8080
      target_port = "http"
    }
  }
}
