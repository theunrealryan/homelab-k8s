output "grafana_url" {
  description = "Grafana URL through the k3d load balancer."
  value       = "http://${var.grafana_host}:8080"
}

output "grafana_admin_password" {
  description = "Grafana admin password. Read it with: terraform output -raw grafana_admin_password"
  value       = random_password.grafana_admin.result
  sensitive   = true
}
