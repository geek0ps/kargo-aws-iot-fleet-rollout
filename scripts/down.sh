#!/usr/bin/env bash
# Tear everything down so nothing bills between rehearsals.
set -euo pipefail
cd "$(dirname "$0")/../infra"

cluster=$(terraform output -raw cluster_name 2>/dev/null || true)
if [[ -n "$cluster" ]] && kubectl get crd projects.kargo.akuity.io >/dev/null 2>&1; then
  # Kargo Projects carry finalizers that only the Kargo controller can clear,
  # so delete them while Kargo is still running.
  kubectl delete projects.kargo.akuity.io --all --wait --timeout=5m || true
fi

terraform destroy -input=false "$@"
