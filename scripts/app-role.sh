#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: app-role.sh <namespace> [contexto]}"
ctx="${2:-k3d-homelab}"
tries="${APP_ROLE_WAIT_TRIES:-60}"

k() { kubectl --context "$ctx" "$@"; }

size=$(k get secret postgres-api -n "$ns" -o go-template='{{len (index .data "password")}}')
if [ "$size" -eq 0 ]; then
  echo "a chave password do Secret postgres-api em $ns está vazia" >&2
  exit 1
fi

found=""
err=""
for _ in $(seq 1 "$tries"); do
  if found=$(k exec -n "$ns" postgres-0 -- psql -X -U postgres -d tasks -tAc "select to_regclass('public.schema_migrations') is not null" 2>&1); then
    if [ "$found" = t ]; then break; fi
    err="schema_migrations ainda não existe; o initContainer migrate não terminou"
  else
    err="$found"
  fi
  sleep 2
done
if [ "$found" != t ]; then
  echo "o banco de $ns não ficou pronto: $err" >&2
  exit 1
fi

{
  echo 'SET log_min_error_statement = panic;'
  k get secret postgres-api -n "$ns" -o go-template='\set pw {{index .data "password" | base64decode}}{{"\n"}}'
  cat <<'SQL'
BEGIN;
SELECT 'CREATE ROLE tasks_app LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'tasks_app') \gexec
ALTER ROLE tasks_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'pw';
GRANT CONNECT ON DATABASE tasks TO tasks_app;
GRANT USAGE ON SCHEMA public TO tasks_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO tasks_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO tasks_app;
ALTER DEFAULT PRIVILEGES FOR ROLE tasks IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO tasks_app;
ALTER DEFAULT PRIVILEGES FOR ROLE tasks IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO tasks_app;
REVOKE INSERT, UPDATE, DELETE ON public.schema_migrations FROM tasks_app;
COMMIT;
SQL
} | k exec -i -n "$ns" postgres-0 -- psql -X -q -U postgres -d tasks -v ON_ERROR_STOP=1
echo "papel tasks_app pronto em $ns"
