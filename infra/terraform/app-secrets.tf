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

ephemeral "random_password" "postgres_backup" {
  for_each = var.postgres_backup_password_revisions

  length  = 32
  special = false
}

ephemeral "random_password" "postgres_api" {
  for_each = var.postgres_api_password_revisions

  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "postgres_backup" {
  for_each = var.postgres_backup_password_revisions

  metadata {
    name      = "postgres-backup"
    namespace = each.key
    labels = {
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }

  data_wo = {
    password = ephemeral.random_password.postgres_backup[each.key].result
  }
  data_wo_revision = each.value

  lifecycle {
    prevent_destroy = true
  }
}

resource "kubernetes_secret_v1" "postgres_api" {
  for_each = var.postgres_api_password_revisions

  metadata {
    name      = "postgres-api"
    namespace = each.key
    labels = {
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }

  data_wo = {
    password = ephemeral.random_password.postgres_api[each.key].result
  }
  data_wo_revision = each.value

  lifecycle {
    prevent_destroy = true
  }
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
