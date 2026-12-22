#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: restore.sh <namespace> <arquivo.dump> [contexto]}"
file="${2:?uso: restore.sh <namespace> <arquivo.dump> [contexto]}"
ctx="${3:-k3d-homelab}"

test -s "$file"

if [ "$ns" != "tasks-dev" ] && [ "${CONFIRM:-}" != "$ns" ]; then
  read -r -p "restore com --clean apaga as tabelas do $ns; digite o namespace para seguir: " answer </dev/tty
  [ "$answer" = "$ns" ] || { echo "cancelado" >&2; exit 1; }
fi

k() { kubectl --context "$ctx" -n "$ns" "$@"; }

k exec -i postgres-0 -- pg_restore --list <"$file" >/dev/null || { echo "$file não é um dump legível pelo pg_restore; a API não foi parada" >&2; exit 1; }

k get secret postgres-api -o name >/dev/null || { echo "o Secret postgres-api não existe em $ns; sem ele o app-role.sh falharia depois do pg_restore. A API não foi parada" >&2; exit 1; }

replicas="${REPLICAS:-$(k get deploy tasks-api -o jsonpath='{.spec.replicas}')}"
if ! [[ $replicas =~ ^[1-9][0-9]*$ ]]; then
  echo "réplicas da tasks-api em $ns: '$replicas'. Uma execução anterior pode ter morrido sem devolvê-las. Nada foi parado; rode de novo com REPLICAS=<n> (no prod, 2 é o mínimo do HPA)" >&2
  exit 1
fi
bring_back() {
  status=$?
  if [ "$status" -ne 0 ] && [ -n "${restoring:-}" ]; then
    echo "restore falhou; a transação foi desfeita e o banco ficou como antes" >&2
  fi
  k scale deploy/tasks-api --replicas="$replicas" >/dev/null
  k rollout status deploy/tasks-api --timeout=180s >/dev/null
  echo "tasks-api de volta com $replicas réplica(s)"
}
trap bring_back EXIT

k scale deploy/tasks-api --replicas=0 >/dev/null
if ! k wait --for=delete pod -l app.kubernetes.io/name=tasks-api --timeout=90s >/dev/null; then
  left=$(k get pod -l app.kubernetes.io/name=tasks-api -o name)
  if [ -n "$left" ]; then
    echo "a tasks-api ainda tem pods; o restore não começou" >&2
    exit 1
  fi
fi
echo "tasks-api parada durante o restore"

restoring=1
k exec -i postgres-0 -- pg_restore -U postgres -d tasks --clean --if-exists --single-transaction --no-acl <"$file"
restoring=
APP_ROLE_WAIT_TRIES=5 bash "$(dirname "$0")/app-role.sh" "$ns" "$ctx" || { echo "restore concluído, mas o app-role.sh falhou; a API volta sem permissões. Rode: bash scripts/app-role.sh $ns $ctx" >&2; exit 1; }
k exec postgres-0 -- psql -U postgres -d tasks -tAc "select count(*) from tasks"
