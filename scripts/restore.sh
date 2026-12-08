#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: restore.sh <namespace> <arquivo.dump> [contexto]}"
file="${2:?uso: restore.sh <namespace> <arquivo.dump> [contexto]}"
ctx="${3:-k3d-homelab}"

test -s "$file"
kubectl exec -i -n "$ns" postgres-0 --context "$ctx" -- pg_restore -U postgres -d tasks --clean --if-exists --exit-on-error < "$file"
kubectl exec -n "$ns" postgres-0 --context "$ctx" -- psql -U postgres -d tasks -tAc "select count(*) from tasks"
