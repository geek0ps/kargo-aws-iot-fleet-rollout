#!/usr/bin/env bash
# Build the three images for arm64, push them to ECR, and deploy
# rollout-bridge + one gateway-sim Deployment per IoT thing.
# The verifier is pushed as :latest; Kargo runs it from the AnalysisTemplate.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tfo() { terraform -chdir="$root/infra" output "$@"; }

export AWS_PROFILE="${AWS_PROFILE:-$(tfo -raw aws_profile 2>/dev/null || echo labs-dev)}"
region=$(tfo -raw region)
registry=$(tfo -raw ecr_registry)
repos=$(tfo -json ecr_repositories)
tag="${IMAGE_TAG:-$(date +%Y%m%d-%H%M%S)}"

docker info >/dev/null 2>&1 || { echo "Docker isn't running; start Docker Desktop and retry." >&2; exit 1; }
aws ecr get-login-password --region "$region" | docker login --username AWS --password-stdin "$registry" >/dev/null

image() { echo "$(jq -r --arg s "$1" '.[$s]' <<<"$repos"):$tag"; }
for svc in gateway-sim rollout-bridge verifier; do
  img=$(image "$svc")
  echo "==> $img"
  docker buildx build --platform linux/arm64 --provenance=false \
    -t "$img" -t "${img%:*}:latest" --push "$root/services/$svc"
done

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

sed "s|__BRIDGE_IMAGE__|$(image rollout-bridge)|" "$root/deploy/rollout-bridge.yaml" > "$out/rollout-bridge.yaml"

# Terraform created one cert Secret per thing, labeled with its model and group.
kubectl -n gateways get secrets -l app.kubernetes.io/part-of=gateway-sim -o json |
  jq -r '.items[].metadata.labels | "\(."fleet.demo/thing-name") \(."fleet.demo/model") \(."fleet.demo/group")"' |
while read -r thing model group; do
  sed -e "s|__THING__|$thing|g" -e "s|__MODEL__|$model|g" -e "s|__GROUP__|$group|g" \
      -e "s|__GATEWAY_IMAGE__|$(image gateway-sim)|g" \
      "$root/deploy/gateway.yaml.tmpl" > "$out/gw-$thing.yaml"
done

# The bridge reads the GitHub token from fleet-system/fleet-repo (optional for
# a public repo). Apply just that Secret from the gitignored creds file.
creds="$root/kargo/secrets/git-credentials.yaml"
if [[ -f "$creds" ]] && ! grep -q REPLACE_ME "$creds"; then
  yq 'select(.metadata.namespace == "fleet-system")' "$creds" | kubectl apply -f -
fi

kubectl apply -f "$out"
kubectl -n fleet-system rollout status deploy/rollout-bridge --timeout=180s
kubectl -n gateways wait --for=condition=Available deploy -l app.kubernetes.io/name=gateway-sim --timeout=180s
echo "Deployed tag $tag"
