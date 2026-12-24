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
fresh=

step "cluster"
k3d cluster create --config cluster/k3d.yaml
fresh=1

step "ip fixo dos nós"
net=k3d-homelab
addresses=$(docker ps --filter label=k3d.cluster=homelab --format '{{.Names}}' |
  xargs docker inspect --format "{{slice .Name 1}} {{(index .NetworkSettings.Networks \"$net\").IPAddress}}")
echo "$addresses"
k3d cluster stop homelab
while read -r name ip; do
  docker network disconnect "$net" "$name"
  docker network connect --ip "$ip" "$net" "$name"
done <<<"$addresses"
k3d cluster start homelab
kubectl apply -f k8s/overlays/dev/namespace.yaml -f k8s/overlays/prod/namespace.yaml --context "$ctx"

step "terraform"
terraform -chdir=infra/terraform init -input=false
terraform -chdir=infra/terraform plan -input=false -out=tfplan
terraform -chdir=infra/terraform apply -input=false tfplan

step "terraform idempotente"
terraform -chdir=infra/terraform plan -input=false -detailed-exitcode

step "dev"
kubectl apply -k k8s/overlays/dev --context "$ctx"
kubectl -n tasks-dev rollout status statefulset/postgres --context "$ctx" --timeout=300s
bash scripts/app-role.sh tasks-dev "$ctx"
kubectl -n tasks-dev rollout status deployment/tasks-api --context "$ctx" --timeout=300s
bash scripts/backup-role.sh tasks-dev
kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost "$work/ca.crt"
kubectl get nodes -o wide --context "$ctx"
kubectl get deployments -n kube-system -o wide --context "$ctx"

step "backup e restore no dev"
psql_dev() { kubectl exec -n tasks-dev postgres-0 --context "$ctx" -- psql -U postgres -d tasks -tAqc "$1"; }
backup_job() {
  local ns="$1" name="$2" state=""
  kubectl create job "$name" --from=cronjob/postgres-backup -n "$ns" --context "$ctx"
  for _ in $(seq 1 190); do
    state=$(kubectl get job "$name" -n "$ns" --context "$ctx" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')
    case "$state" in *Complete* | *Failed*) break ;; esac
    sleep 5
  done
  kubectl logs "job/$name" -n "$ns" --context "$ctx" --all-containers | tail -5 || true
  case "$state" in *Complete*) ;; *) echo "job $name em $ns terminou com '$state'" >&2; return 1 ;; esac
}
psql_dev "insert into tasks (title) select 'bootstrap ' || g from generate_series(1, 3) g"
before=$(psql_dev "select count(*) from tasks")
backup_job tasks-dev bootstrap-backup
dump=$(BACKUP_DIR="$work" bash scripts/backup.sh tasks-dev "$ctx")

step "volume novo do postgres no dev"
pvc_created=$(date -u -d "$(kubectl get pvc data-postgres-0 -n tasks-dev --context "$ctx" -o jsonpath='{.metadata.creationTimestamp}')" +%s)
if [ "$fresh" != 1 ] || [ "$pvc_created" -lt "$start" ]; then
  echo "recusado: o PVC data-postgres-0 só é apagado num cluster que este script acabou de criar" >&2
  exit 1
fi
old_sysid=$(psql_dev "select system_identifier from pg_control_system()")
for _ in $(seq 1 60); do
  kubectl exec postgres-0 -c wal-archiver -n tasks-dev --context "$ctx" -- sh -c "ls /wal-archive/$old_sysid/base | grep -q '^2'" 2>/dev/null && break
  sleep 2
done
kubectl scale statefulset/postgres --replicas=0 -n tasks-dev --context "$ctx"
kubectl wait --for=delete pod/postgres-0 -n tasks-dev --context "$ctx" --timeout=120s
kubectl delete pvc data-postgres-0 -n tasks-dev --context "$ctx" --timeout=120s
kubectl scale statefulset/postgres --replicas=1 -n tasks-dev --context "$ctx"
kubectl -n tasks-dev rollout status statefulset/postgres --context "$ctx" --timeout=300s
app_role=$(psql_dev "select count(*) from pg_roles where rolname = 'tasks_app'")
echo "papéis tasks_app em pg_roles antes do restore: $app_role"
if [ "$app_role" != 0 ]; then
  echo "o papel tasks_app existe antes do restore: o volume não é novo" >&2
  exit 1
fi
bash scripts/restore.sh tasks-dev "$dump" "$ctx"
bash scripts/backup-role.sh tasks-dev "$ctx"
backup_job tasks-dev bootstrap-backup-after-restore
after=$(psql_dev "select count(*) from tasks")
echo "tarefas antes do backup: $before; depois do restore: $after"
if [ "$after" != "$before" ] || [ "$after" -lt 3 ]; then
  echo "restore do dev voltou com $after tarefas, esperado $before" >&2
  exit 1
fi
api_conn=0
for _ in $(seq 1 30); do
  api_conn=$(psql_dev "select count(*) from pg_stat_activity where datname = 'tasks' and usename = 'tasks_app'")
  [ "$api_conn" -ge 1 ] && break
  sleep 2
done
owner_conn=$(psql_dev "select count(*) from pg_stat_activity where datname = 'tasks' and usename = 'tasks'")
echo "conexões da API como tasks_app: $api_conn; como tasks: $owner_conn"
if [ "$api_conn" -lt 1 ] || [ "$owner_conn" -ne 0 ]; then
  echo "a API não está conectada só como tasks_app depois do restore" >&2
  exit 1
fi
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost "$work/ca.crt"

step "pitr no dev"
OLD_COUNT="$before" bash tests/pitr/check.sh tasks-dev "$ctx"

step "prod sync em $revision"
bash scripts/prod-preflight.sh "$revision" "$ctx"
kubectl patch application tasks-prod -n argocd --context "$ctx" --type merge \
  -p '{"operation":{"initiatedBy":{"username":"admin"},"sync":{"revision":"'"$revision"'","prune":true,"syncOptions":["ServerSideApply=true"]},"retry":{"limit":3,"backoff":{"duration":"15s","factor":2,"maxDuration":"1m"}}}}'
argo_state() {
  kubectl get application tasks-prod -n argocd --context "$ctx" \
    -o jsonpath='{.status.operationState.phase} {.status.operationState.message}{"\n"}'
}
APP_ROLE_WAIT_TRIES=150 bash scripts/app-role.sh tasks-prod "$ctx" || {
  echo "app-role.sh falhou no prod; operationState do Application:" >&2
  argo_state >&2
  exit 1
}
phase=""
for _ in $(seq 1 60); do
  phase=$(kubectl get application tasks-prod -n argocd --context "$ctx" -o jsonpath='{.status.operationState.phase}')
  case "$phase" in Succeeded | Failed | Error) break ;; esac
  sleep 10
done
argo_state
[ "$phase" = "Succeeded" ]
kubectl -n tasks-prod rollout status statefulset/postgres --context "$ctx" --timeout=300s
kubectl -n tasks-prod rollout status deployment/tasks-api --context "$ctx" --timeout=300s
bash scripts/backup-role.sh tasks-prod

step "prod backup e retain dos volumes"
kubectl create job bootstrap-backup --from=cronjob/postgres-backup -n tasks-prod --context "$ctx"
state=""
for _ in $(seq 1 190); do
  state=$(kubectl get job bootstrap-backup -n tasks-prod --context "$ctx" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')
  case "$state" in *Complete* | *Failed*) break ;; esac
  sleep 5
done
kubectl logs job/bootstrap-backup -n tasks-prod --context "$ctx" --all-containers | tail -5 || true
case "$state" in *Complete*) ;; *) echo "job de backup do prod terminou com '$state'" >&2; exit 1 ;; esac
for pvc in data-postgres-0 postgres-backups; do
  pv=$(kubectl get pvc "$pvc" -n tasks-prod --context "$ctx" -o jsonpath='{.spec.volumeName}')
  kubectl patch pv "$pv" --context "$ctx" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
done
bash scripts/prod-preflight.sh "$revision" "$ctx" data-postgres-0,postgres-backups

bash scripts/smoke.sh https://127.0.0.1:8443 tasks.localhost "$work/ca.crt"

step "pronto"
