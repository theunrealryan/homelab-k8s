#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: backup-role.sh <namespace> [contexto]}"
ctx="${2:-k3d-homelab}"

size=$(kubectl get secret postgres-backup -n "$ns" --context "$ctx" -o go-template='{{len (index .data "password")}}')
if [ "$size" -eq 0 ]; then
  echo "a chave password do Secret postgres-backup em $ns está vazia" >&2
  exit 1
fi

{
  echo 'SET log_min_error_statement = panic;'
  kubectl get secret postgres-backup -n "$ns" --context "$ctx" -o go-template='\set pw {{index .data "password" | base64decode}}{{"\n"}}'
  cat <<'SQL'
SELECT 'CREATE ROLE backup LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'backup') \gexec
ALTER ROLE backup WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'pw';
GRANT pg_read_all_data TO backup;
GRANT CONNECT ON DATABASE tasks TO backup;
SQL
} | kubectl exec -i -n "$ns" postgres-0 --context "$ctx" -- psql -X -q -U postgres -d tasks -v ON_ERROR_STOP=1
echo "papel backup pronto em $ns"
