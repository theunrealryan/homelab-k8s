#!/usr/bin/env bash
set -euo pipefail

ctx=k3d-homelab
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
revision="${SYNC_REVISION:-$(git fetch -q origin main && git rev-parse origin/main)}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
start=$(date +%s)
step() { echo "[$(( $(date +%s) - start ))s] $*"; }

step "cluster"
k3d cluster create --config cluster/k3d.yaml
kubectl apply -f k8s/overlays/dev/namespace.yaml -f k8s/overlays/prod/namespace.yaml --context "$ctx"

step "terraform"
terraform -chdir=infra/terraform init -input=false
terraform -chdir=infra/terraform plan -input=false -out=tfplan
terraform -chdir=infra/terraform apply -input=false tfplan

step "dev"
docker build -t tasks-api:dev app
k3d image import tasks-api:dev -c homelab
kubectl apply -k k8s/overlays/dev --context "$ctx"
kubectl -n tasks-dev rollout status deployment/tasks-api --context "$ctx" --timeout=300s
kubectl -n tasks-dev rollout status statefulset/postgres --context "$ctx" --timeout=300s
bash scripts/backup-role.sh tasks-dev
kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost "$work/ca.crt"

step "prod sync em $revision"
kubectl patch application tasks-prod -n argocd --context "$ctx" --type merge \
  -p '{"operation":{"initiatedBy":{"username":"admin"},"sync":{"revision":"'"$revision"'","prune":true,"syncOptions":["ServerSideApply=true"]},"retry":{"limit":3,"backoff":{"duration":"15s","factor":2,"maxDuration":"1m"}}}}'
phase=""
for _ in $(seq 1 60); do
  phase=$(kubectl get application tasks-prod -n argocd --context "$ctx" -o jsonpath='{.status.operationState.phase}')
  case "$phase" in Succeeded | Failed | Error) break ;; esac
  sleep 10
done
kubectl get application tasks-prod -n argocd --context "$ctx" \
  -o jsonpath='{.status.operationState.phase} {.status.operationState.message}{"\n"}'
[ "$phase" = "Succeeded" ]
kubectl -n tasks-prod rollout status statefulset/postgres --context "$ctx" --timeout=300s
kubectl -n tasks-prod rollout status deployment/tasks-api --context "$ctx" --timeout=300s
bash scripts/backup-role.sh tasks-prod
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.localhost "$work/ca.crt"

step "pronto"
