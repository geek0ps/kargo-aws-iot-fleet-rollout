data "aws_caller_identity" "current" {}

data "aws_iot_endpoint" "data" {
  endpoint_type = "iot:Data-ATS"
}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  iot_arn      = "arn:aws:iot:${var.region}:${local.account_id}"
  thing_types  = ["gw-model-a", "gw-model-b"]
  thing_groups = ["lab", "pilot-model-a", "pilot-model-b", "prod-model-a", "prod-model-b"]
}

# Note: on destroy, IoT requires a thing type to be deprecated for 5 minutes
# before it can be deleted; the provider waits for that automatically.
resource "aws_iot_thing_type" "this" {
  for_each = toset(local.thing_types)
  name     = each.value
}

resource "aws_iot_thing_group" "this" {
  for_each = toset(local.thing_groups)
  name     = each.value

  properties {
    description = "Kargo stage target: ${each.value}"
  }
}

resource "aws_iot_thing" "gateway" {
  for_each = var.gateways

  name            = each.key
  thing_type_name = aws_iot_thing_type.this[each.value.model].name

  attributes = {
    model = each.value.model
    group = each.value.group
  }
}

resource "aws_iot_thing_group_membership" "gateway" {
  for_each = var.gateways

  thing_name       = aws_iot_thing.gateway[each.key].name
  thing_group_name = aws_iot_thing_group.this[each.value.group].name
}

# AWS-generated key pair per gateway. The private key lives in Terraform state
# (fine for a throwaway demo; use CSRs for anything real).
resource "aws_iot_certificate" "gateway" {
  for_each = var.gateways
  active   = true
}

resource "aws_iot_thing_principal_attachment" "gateway" {
  for_each = var.gateways

  thing     = aws_iot_thing.gateway[each.key].name
  principal = aws_iot_certificate.gateway[each.key].arn
}

resource "aws_iot_policy_attachment" "gateway" {
  for_each = var.gateways

  policy = aws_iot_policy.gateway.name
  target = aws_iot_certificate.gateway[each.key].arn
}

# One policy for every device, scoped with policy variables: a device may only
# connect as its own thing name and only touch its own topics, shadow and jobs.
# `$${...}` is Terraform escaping for a literal IoT policy variable.
locals {
  thing = "$${iot:Connection.Thing.ThingName}"
}

resource "aws_iot_policy" "gateway" {
  name = "${var.name}-gateway"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "iot:Connect"
        Resource  = "${local.iot_arn}:client/${local.thing}"
        Condition = { Bool = { "iot:Connection.Thing.IsAttached" = "true" } }
      },
      {
        Effect = "Allow"
        Action = "iot:Publish"
        Resource = [
          "${local.iot_arn}:topic/stores/${local.thing}/txn",
          "${local.iot_arn}:topic/$aws/things/${local.thing}/shadow/*",
          "${local.iot_arn}:topic/$aws/things/${local.thing}/jobs/*",
        ]
      },
      {
        Effect = "Allow"
        Action = "iot:Subscribe"
        Resource = [
          "${local.iot_arn}:topicfilter/stores/${local.thing}/cmd",
          "${local.iot_arn}:topicfilter/$aws/things/${local.thing}/shadow/*",
          "${local.iot_arn}:topicfilter/$aws/things/${local.thing}/jobs/*",
        ]
      },
      {
        Effect = "Allow"
        Action = "iot:Receive"
        Resource = [
          "${local.iot_arn}:topic/stores/${local.thing}/cmd",
          "${local.iot_arn}:topic/$aws/things/${local.thing}/shadow/*",
          "${local.iot_arn}:topic/$aws/things/${local.thing}/jobs/*",
        ]
      },
    ]
  })
}

# ---------- Rule: stores/+/txn -> DynamoDB ----------

data "aws_iam_policy_document" "iot_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["iot.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "iot_rule" {
  name               = "${var.name}-iot-rule"
  assume_role_policy = data.aws_iam_policy_document.iot_assume.json
}

resource "aws_cloudwatch_log_group" "iot_rule_errors" {
  name              = "/${var.name}/iot-rule-errors"
  retention_in_days = 3
}

resource "aws_iam_role_policy" "iot_rule" {
  name = "write-transactions"
  role = aws_iam_role.iot_rule.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "dynamodb:PutItem"
        Resource = aws_dynamodb_table.transactions.arn
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.iot_rule_errors.arn}:*"
      },
    ]
  })
}

resource "aws_iot_topic_rule" "txn_to_dynamodb" {
  name        = "${replace(var.name, "-", "_")}_txn_to_dynamodb"
  enabled     = true
  sql_version = "2016-03-23"
  sql         = "SELECT *, topic(2) AS store_id, timestamp() AS received_at FROM 'stores/+/txn'"

  dynamodbv2 {
    role_arn = aws_iam_role.iot_rule.arn
    put_item {
      table_name = aws_dynamodb_table.transactions.name
    }
  }

  # A delivery failure here would look exactly like a lost transaction, so make
  # sure it is visible.
  error_action {
    cloudwatch_logs {
      log_group_name = aws_cloudwatch_log_group.iot_rule_errors.name
      role_arn       = aws_iam_role.iot_rule.arn
    }
  }

  depends_on = [aws_iam_role_policy.iot_rule]
}
