#!/usr/bin/env bash
# Stand the whole demo environment up (~15-20 min, most of it EKS).
set -euo pipefail
cd "$(dirname "$0")/../infra"

terraform init -input=false
terraform apply -input=false "$@"

eval "$(terraform output -raw kubeconfig_command)"
echo
echo "Kargo admin password: $(terraform output -raw kargo_admin_password)"
echo "Kargo UI:             $(terraform output -raw kargo_ui)"
