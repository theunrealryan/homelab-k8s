#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: default-privileges.sh <namespace> <papel-criador> [contexto]}"
creator="${2:?uso: default-privileges.sh <namespace> <papel-criador> [contexto]}"
ctx="${3:-k3d-homelab}"

case "$creator" in
  tasks | postgres) ;;
  *) echo "papel criador deve ser tasks ou postgres" >&2; exit 2 ;;
esac

out=$(kubectl exec -i -n "$ns" postgres-0 --context "$ctx" -- psql -X -q -U postgres -d tasks -v ON_ERROR_STOP=1 -tA <<SQL
BEGIN;
SET ROLE $creator;
CREATE TABLE default_privileges_probe (id serial PRIMARY KEY);
SELECT format('%s=%s', p, has_table_privilege('tasks_app', 'default_privileges_probe', p)) FROM unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p;
SELECT format('SEQUENCE=%s', has_sequence_privilege('tasks_app', 'default_privileges_probe_id_seq', 'USAGE'));
ROLLBACK;
SQL
)

printf '%s\n' "$out"
missing=0
for want in SELECT=t INSERT=t UPDATE=t DELETE=t SEQUENCE=t; do
  if ! grep -qx "$want" <<<"$out"; then
    echo "tasks_app sem ${want%=t} em tabela criada por $creator" >&2
    missing=1
  fi
done
[ "$missing" -eq 0 ]
echo "tasks_app recebeu SELECT, INSERT, UPDATE e DELETE na tabela criada por $creator"
