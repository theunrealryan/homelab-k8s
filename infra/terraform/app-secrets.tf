ephemeral "random_password" "postgres_app" {
  for_each = var.postgres_password_revisions

  length  = 32
  special = false
}

ephemeral "random_password" "postgres_superuser" {
  for_each = var.postgres_password_revisions

  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "postgres" {
  for_each = var.postgres_password_revisions

  metadata {
    name      = "postgres"
    namespace = each.key
    labels = {
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }

  data_wo = {
    password           = ephemeral.random_password.postgres_app[each.key].result
    superuser-password = ephemeral.random_password.postgres_superuser[each.key].result
  }
  data_wo_revision = each.value

  lifecycle {
    prevent_destroy = true
  }
}
