locals {
  probe_labels = { "app.kubernetes.io/name" = "blackbox-exporter" }
}

resource "kubernetes_config_map_v1" "blackbox_exporter" {
  metadata {
    name      = "blackbox-exporter"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
    labels    = local.probe_labels
  }

  data = {
    "blackbox.yml" = file("${path.module}/files/blackbox.yml")
  }
}

resource "kubernetes_deployment_v1" "blackbox_exporter" {
  metadata {
    name      = "blackbox-exporter"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
    labels    = local.probe_labels
  }

  spec {
    replicas = 1

    selector {
      match_labels = local.probe_labels
    }

    template {
      metadata {
        labels = local.probe_labels
        annotations = {
          "checksum/config" = sha256(kubernetes_config_map_v1.blackbox_exporter.data["blackbox.yml"])
        }
      }

      spec {
        automount_service_account_token = false

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "blackbox-exporter"
          image = var.blackbox_exporter_image
          args  = ["--config.file=/config/blackbox.yml"]

          port {
            name           = "http"
            container_port = 9115
          }

          readiness_probe {
            http_get {
              path = "/-/healthy"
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
            name       = "config"
            mount_path = "/config"
            read_only  = true
          }

          volume_mount {
            name       = "ca"
            mount_path = "/ca"
            read_only  = true
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.blackbox_exporter.metadata[0].name
          }
        }

        volume {
          name = "ca"
          secret {
            secret_name = "blackbox-exporter-ca"
            items {
              key  = "ca.crt"
              path = "ca.crt"
            }
          }
        }
      }
    }
  }

  depends_on = [helm_release.homelab_ca]
}

resource "kubernetes_network_policy_v1" "probe_egress_traefik" {
  metadata {
    name      = "blackbox-exporter-egress-traefik"
    namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = local.probe_labels
    }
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
            "app.kubernetes.io/name" = "traefik"
          }
        }
      }
      ports {
        port     = 8443
        protocol = "TCP"
      }
    }
  }

  depends_on = [kubernetes_network_policy_v1.platform_egress]
}
