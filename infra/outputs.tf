output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "kubernetes_version" {
  value = aws_eks_cluster.this.version
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${var.region} --name ${aws_eks_cluster.this.name} --profile ${var.aws_profile}"
}

output "kargo_ui" {
  value = "kubectl -n kargo port-forward svc/kargo-api 8443:443  # then https://localhost:8443 (user: admin)"
}

output "kargo_admin_password" {
  value     = random_password.kargo_admin.result
  sensitive = true
}

output "ecr_repositories" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "ecr_registry" {
  value = split("/", aws_ecr_repository.this["verifier"].repository_url)[0]
}

output "iot_endpoint" {
  value = data.aws_iot_endpoint.data.endpoint_address
}

output "thing_group_arns" {
  value = { for k, g in aws_iot_thing_group.this : k => g.arn }
}

output "transactions_table" {
  value = aws_dynamodb_table.transactions.name
}

output "bridge_role_arn" {
  value = aws_iam_role.bridge.arn
}

output "verifier_role_arn" {
  value = aws_iam_role.verifier.arn
}

output "service_account_bindings" {
  description = "Pod Identity bindings: create these ServiceAccounts and the pods get the role automatically."
  value = {
    bridge   = "${var.bridge_namespace}/${var.bridge_service_account}"
    verifier = "${var.kargo_project_namespace}/${var.verifier_service_account}"
  }
}

output "region" {
  value = var.region
}

output "aws_profile" {
  value = var.aws_profile
}

output "gateways" {
  value = var.gateways
}
