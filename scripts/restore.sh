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
sql() { timeout -k 2 10 kubectl --context "$ctx" -n "$ns" exec postgres-0 -- psql -X -U postgres -d tasks -tAc "$1"; }
sessions="select count(*) from pg_stat_activity where datname = 'tasks' and application_name = 'pg_restore'"
tasks_oid="select coalesce(to_regclass('public.tasks')::oid, 0)"

k exec -i postgres-0 -- pg_restore -f - <"$file" | grep '^COPY public.tasks ' >/dev/null || { echo "não foi possível ler $file como um dump inteiro com a tabela tasks; a API não foi parada" >&2; exit 1; }

k get secret postgres-api -o name >/dev/null || { echo "o Secret postgres-api não existe em $ns; sem ele o app-role.sh falharia depois do pg_restore. A API não foi parada" >&2; exit 1; }

current=$(k get deploy tasks-api -o jsonpath='{.spec.replicas}')
replicas="${REPLICAS:-$current}"
if ! [[ $replicas =~ ^[1-9][0-9]*$ ]]; then
  echo "réplicas da tasks-api em $ns: '$replicas'. Uma execução anterior pode ter morrido sem devolvê-las. Nada foi parado; rode de novo com REPLICAS=<n> (no prod, 2 é o mínimo do HPA)" >&2
  exit 1
fi

spec=$(k get deploy tasks-api -o jsonpath='{.spec.template.spec}')
if ! refusal=$(printf '{"apiVersion":"v1","kind":"Pod","metadata":{"generateName":"restore-check-"},"spec":%s}' "$spec" | k create --dry-run=server -f - 2>&1) && [[ $refusal != *"is forbidden: exceeded quota"* ]]; then
  echo "o cluster recusou um pod igual ao da tasks-api em $ns:" >&2
  echo "$refusal" >&2
  if [ "$current" != 0 ]; then
    echo "ela não voltaria depois do restore. A API não foi parada" >&2
    exit 1
  fi
  echo "a API já estava em zero, então o restore segue; ela só volta quando o cluster aceitar o pod" >&2
fi

safety="nenhum, por SKIP_SAFETY_DUMP=1"
before=""
explain_failure() {
  local after="" deadline=$(($(date +%s) + 120))
  echo "o restore falhou ou foi interrompido; conferindo no banco, por até 2 min, se a transação foi até o fim. Ctrl-C não interrompe esta parte, para a API voltar no fim" >&2
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if [ "$(sql "$sessions" 2>/dev/null)" = 0 ] && after=$(sql "$tasks_oid" 2>/dev/null); then break; fi
    after=""
    sleep 2
  done
  if [ -z "$before" ] || [ -z "$after" ] || [ "$before$after" = 00 ]; then
    echo "não foi possível saber se o banco ficou com os dados antigos ou com os do dump. Rode no postgres-0, quando ele responder:" >&2
    echo "  $sessions;  (0: o pg_restore terminou)" >&2
    echo "  $tasks_oid;  (${before:-valor não lido} antes do restore; outro valor: o dump foi aplicado, e falta rodar bash scripts/app-role.sh $ns $ctx)" >&2
  elif [ "$after" = "$before" ]; then
    echo "a transação foi desfeita e o banco ficou como antes" >&2
  else
    echo "a transação foi confirmada: o banco tem os dados do dump, apesar do erro. Confira a contagem de tarefas" >&2
    APP_ROLE_WAIT_TRIES=5 timeout -k 5 "${APP_ROLE_LIMIT_S:-60}" bash "$(dirname "$0")/app-role.sh" "$ns" "$ctx" || echo "o app-role.sh falhou; a API volta sem permissões. Rode: bash scripts/app-role.sh $ns $ctx" >&2
  fi
  echo "dump do estado anterior: $safety" >&2
}
bring_back() {
  status=$?
  trap '' INT TERM HUP
  if [ "$status" -ne 0 ] && [ -n "${restoring:-}" ]; then
    explain_failure
  fi
  k scale deploy/tasks-api --replicas="$replicas" >/dev/null
  k rollout status deploy/tasks-api --timeout=180s >/dev/null
  echo "tasks-api de volta com $replicas réplica(s)"
}
trap bring_back EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

k scale deploy/tasks-api --replicas=0 >/dev/null
if ! k wait --for=delete pod -l app.kubernetes.io/name=tasks-api --timeout=90s >/dev/null; then
  left=$(k get pod -l app.kubernetes.io/name=tasks-api -o name)
  if [ -n "$left" ]; then
    echo "a tasks-api ainda tem pods; o restore não começou" >&2
    exit 1
  fi
fi
echo "tasks-api parada durante o restore"

if [ "${SKIP_SAFETY_DUMP:-}" != 1 ]; then
  safety=$(bash "$(dirname "$0")/backup.sh" "$ns" "$ctx") || {
    echo "o dump do estado atual falhou; o restore não começou. Se o banco está quebrado e não aceita dump, rode de novo com SKIP_SAFETY_DUMP=1: o estado atual se perde" >&2
    exit 1
  }
fi
echo "dump do estado anterior: $safety"
before=$(sql "$tasks_oid") || before=""

restoring=1
k exec -i postgres-0 -- pg_restore -U postgres -d tasks --clean --if-exists --single-transaction --no-acl <"$file"
APP_ROLE_WAIT_TRIES=5 bash "$(dirname "$0")/app-role.sh" "$ns" "$ctx" || { restoring=; echo "restore concluído, mas o app-role.sh falhou; a API volta sem permissões. Rode: bash scripts/app-role.sh $ns $ctx" >&2; exit 1; }
restoring=
k exec postgres-0 -- psql -U postgres -d tasks -tAc "select count(*) from tasks"
