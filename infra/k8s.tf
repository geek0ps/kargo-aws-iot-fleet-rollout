# In-cluster bootstrap: cert-manager -> Argo Rollouts (CRDs only needed for
# AnalysisTemplates) -> Kargo, plus the namespaces, device certificates and
# config the demo workloads read. No LoadBalancers are created; reach the Kargo
# UI with `kubectl port-forward` (see outputs).

resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.cert_manager_version
  namespace        = "cert-manager"
  create_namespace = true
  wait             = true
  timeout          = 600

  values = [yamlencode({
    crds = { enabled = true }
  })]

  depends_on = [aws_eks_node_group.this, aws_eks_addon.coredns] # needs a node and DNS
}

resource "helm_release" "argo_rollouts" {
  name             = "argo-rollouts"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-rollouts"
  version          = var.argo_rollouts_chart_version
  namespace        = "argo-rollouts"
  create_namespace = true
  wait             = true

  values = [yamlencode({
    controller = { replicas = 1 }
    dashboard  = { enabled = false }
  })]

  depends_on = [aws_eks_node_group.this, aws_eks_addon.coredns] # needs a node and DNS
}

resource "random_password" "kargo_admin" {
  length  = 20
  special = false
}

resource "random_password" "kargo_token_signing_key" {
  length  = 32
  special = false
}

resource "helm_release" "kargo" {
  name             = "kargo"
  repository       = "oci://ghcr.io/akuity/kargo-charts"
  chart            = "kargo"
  version          = var.kargo_chart_version
  namespace        = "kargo"
  create_namespace = true
  wait             = true
  timeout          = 600

  set_sensitive = [
    {
      name  = "api.adminAccount.passwordHash"
      value = random_password.kargo_admin.bcrypt_hash
    },
    {
      name  = "api.adminAccount.tokenSigningKey"
      value = random_password.kargo_token_signing_key.result
    },
  ]

  # Kargo needs cert-manager for its self-signed API/webhook certs, and the
  # Rollouts CRDs must exist at startup for AnalysisTemplate support.
  depends_on = [helm_release.cert_manager, helm_release.argo_rollouts]
}

# ---------- Demo namespaces and config ----------

resource "kubernetes_namespace_v1" "gateways" {
  metadata { name = var.gateways_namespace }
  depends_on = [aws_eks_node_group.this, aws_eks_addon.coredns] # needs a node and DNS
}

resource "kubernetes_namespace_v1" "bridge" {
  metadata { name = var.bridge_namespace }
  depends_on = [aws_eks_node_group.this, aws_eks_addon.coredns] # needs a node and DNS
}

data "http" "amazon_root_ca" {
  url = "https://www.amazontrust.com/repository/AmazonRootCA1.pem"
}

# One Secret per simulated gateway: mount it at e.g. /certs.
resource "kubernetes_secret_v1" "gateway_cert" {
  for_each = var.gateways

  metadata {
    name      = "gw-${each.key}"
    namespace = kubernetes_namespace_v1.gateways.metadata[0].name
    labels = {
      "app.kubernetes.io/part-of" = "gateway-sim"
      "fleet.demo/thing-name"     = each.key
      "fleet.demo/model"          = each.value.model
      "fleet.demo/group"          = each.value.group
    }
  }

  data = {
    "cert.pem" = aws_iot_certificate.gateway[each.key].certificate_pem
    "key.pem"  = aws_iot_certificate.gateway[each.key].private_key
    "ca.pem"   = data.http.amazon_root_ca.response_body
  }
}

locals {
  iot_env = {
    AWS_REGION         = var.region
    IOT_ENDPOINT       = data.aws_iot_endpoint.data.endpoint_address
    TRANSACTIONS_TABLE = aws_dynamodb_table.transactions.name
  }
}

resource "kubernetes_config_map_v1" "gateways" {
  metadata {
    name      = "fleet-env"
    namespace = kubernetes_namespace_v1.gateways.metadata[0].name
  }

  data = merge(local.iot_env, {
    "fleet.json" = jsonencode(var.gateways)
  })
}

resource "kubernetes_config_map_v1" "bridge" {
  metadata {
    name      = "fleet-env"
    namespace = kubernetes_namespace_v1.bridge.metadata[0].name
  }

  data = merge(local.iot_env, {
    "thing-groups.json" = jsonencode({ for k, g in aws_iot_thing_group.this : k => g.arn })
  })
}
