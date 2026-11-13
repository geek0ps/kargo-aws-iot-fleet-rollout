# Workload roles, bound to Kubernetes service accounts with EKS Pod Identity.
# The service accounts don't have to exist yet; the association is by name.

data "aws_iam_policy_document" "pod_identity_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

# ---------- rollout-bridge: Kargo http step -> IoT Jobs ----------

resource "aws_iam_role" "bridge" {
  name               = "${var.name}-rollout-bridge"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume.json
}

resource "aws_iam_role_policy" "bridge" {
  name = "iot-jobs"
  role = aws_iam_role.bridge.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # CreateJob is authorised against the job AND every target it names.
        Effect = "Allow"
        Action = "iot:CreateJob"
        Resource = [
          "${local.iot_arn}:job/*",
          "${local.iot_arn}:thinggroup/*",
          "${local.iot_arn}:thing/*",
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["iot:DescribeJob", "iot:ListJobExecutionsForJob", "iot:CancelJob"]
        Resource = "${local.iot_arn}:job/*"
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "bridge" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = var.bridge_namespace
  service_account = var.bridge_service_account
  role_arn        = aws_iam_role.bridge.arn
}

# ---------- verifier: AnalysisTemplate Job ----------

resource "aws_iam_role" "verifier" {
  name               = "${var.name}-verifier"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume.json
}

resource "aws_iam_role_policy" "verifier" {
  name = "verify-delivery"
  role = aws_iam_role.verifier.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Read the reported configRevision; flip the `offline` flag.
        Effect   = "Allow"
        Action   = ["iot:GetThingShadow", "iot:UpdateThingShadow"]
        Resource = "${local.iot_arn}:thing/*"
      },
      {
        # Trigger the outage / test burst over MQTT (HTTPS data-plane publish).
        Effect = "Allow"
        Action = "iot:Publish"
        Resource = [
          "${local.iot_arn}:topic/$aws/things/*/shadow/update",
          "${local.iot_arn}:topic/stores/*/cmd",
        ]
      },
      {
        # Resolve which gateways a stage targets (and pick a sample in prod).
        Effect   = "Allow"
        Action   = "iot:ListThingsInThingGroup"
        Resource = "${local.iot_arn}:thinggroup/*"
      },
      {
        Effect   = "Allow"
        Action   = "dynamodb:Query"
        Resource = aws_dynamodb_table.transactions.arn
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "verifier" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = var.kargo_project_namespace
  service_account = var.verifier_service_account
  role_arn        = aws_iam_role.verifier.arn
}
