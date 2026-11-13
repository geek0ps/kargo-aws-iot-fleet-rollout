# The record of what was actually delivered. One item per transaction.
# Gateways publish one message per txn to stores/{thingName}/txn with at least
# {"txn_id": "..."}; the IoT rule adds store_id from the topic.
resource "aws_dynamodb_table" "transactions" {
  name         = "${var.name}-transactions"
  billing_mode = "PAY_PER_REQUEST" # $0 when idle
  hash_key     = "store_id"
  range_key    = "txn_id"

  attribute {
    name = "store_id"
    type = "S"
  }

  attribute {
    name = "txn_id"
    type = "S"
  }

  # Optional: set an epoch-seconds `expires_at` in the payload to auto-clean.
  ttl {
    attribute_name = "expires_at"
    enabled        = true
  }
}
