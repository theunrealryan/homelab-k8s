output "grafana_url" {
  description = "Grafana URL through the k3d load balancer."
  value       = "http://${var.grafana_host}:8080"
}

output "grafana_admin_password_command" {
  description = "Command that prints the Grafana admin password from its Secret."
  value       = "kubectl get secret ${kubernetes_secret_v1.grafana_admin.metadata[0].name} -n ${var.namespace} --context ${var.kube_context} -o jsonpath='{.data.admin-password}' | base64 -d"
}

output "argocd_admin_password_command" {
  description = "Command that prints the Argo CD admin password from its Secret."
  value       = "kubectl get secret ${kubernetes_secret_v1.argocd_admin.metadata[0].name} -n ${kubernetes_namespace_v1.argocd.metadata[0].name} --context ${var.kube_context} -o jsonpath='{.data.password}' | base64 -d"
}
