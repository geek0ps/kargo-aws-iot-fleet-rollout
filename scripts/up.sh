#!/usr/bin/env bash
# Stand the whole demo up: infra (~15-20 min, mostly EKS), then the services,
# then the Kargo pipeline.
#
#   ./scripts/up.sh                 # everything
#   SKIP_KARGO=1 ./scripts/up.sh    # infra + services only
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root/infra"

terraform init -input=false
terraform apply -input=false "$@"
eval "$(terraform output -raw kubeconfig_command)"

"$root/scripts/deploy-services.sh"

if [[ -z "${SKIP_KARGO:-}" ]]; then
  GIT_REPO_URL="${GIT_REPO_URL:-$(git -C "$root" remote get-url origin)}" "$root/scripts/kargo-apply.sh"
fi

cd "$root/infra"
echo
echo "Kargo admin password: $(terraform output -raw kargo_admin_password)"
echo "Kargo UI:             $(terraform output -raw kargo_ui)"
