#!/usr/bin/env bash
# Render kargo/ with values from Terraform and apply it.
#
#   GIT_REPO_URL=https://github.com/<you>/<repo>.git ./scripts/kargo-apply.sh
#
# Optional: VERIFIER_TAG (default: latest).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
: "${GIT_REPO_URL:?set GIT_REPO_URL to the https URL of the repo that holds fleet-config/}"

tf() { terraform -chdir="$root/infra" output -raw "$1"; }
region=$(tf region)
iot_endpoint=$(tf iot_endpoint)
table=$(tf transactions_table)
verifier_repo=$(terraform -chdir="$root/infra" output -json ecr_repositories | jq -r '.verifier')
verifier_image="$verifier_repo:${VERIFIER_TAG:-latest}"

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

render() { # src dst
  sed -e "s|__GIT_REPO_URL__|$GIT_REPO_URL|g" \
      -e "s|__AWS_REGION__|$region|g" \
      -e "s|__IOT_ENDPOINT__|$iot_endpoint|g" \
      -e "s|__TRANSACTIONS_TABLE__|$table|g" \
      -e "s|__VERIFIER_IMAGE__|$verifier_image|g" \
      "$1" > "$2"
}

for f in "$root"/kargo/*.yaml; do render "$f" "$out/$(basename "$f")"; done

# The Project creates the namespace everything else lives in.
kubectl apply -f "$out/00-project.yaml"
echo "waiting for namespace fleet-demo..."
for _ in $(seq 1 60); do
  kubectl get namespace fleet-demo >/dev/null 2>&1 && break
  sleep 2
done

creds="$root/kargo/secrets/git-credentials.yaml"
if [[ -f "$creds" ]] && ! grep -q REPLACE_ME "$creds"; then
  render "$creds" "$out/git-credentials.yaml"
  kubectl apply -f "$out/git-credentials.yaml"
else
  echo "NOTE: no token in $creds; Kargo will read the repo anonymously (public repos only)." >&2
fi

kubectl apply -f "$out"
echo "Applied. Verifier image: $verifier_image"
