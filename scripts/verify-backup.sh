#!/usr/bin/env bash
set -uo pipefail

ns="${1:?uso: verify-backup.sh <namespace> <arquivo.dump> [contexto]}"
file="${2:?uso: verify-backup.sh <namespace> <arquivo.dump> [contexto]}"
ctx="${3:-k3d-homelab}"

if [ -n "${AGE_IDENTITY_FILE:-}" ]; then
  f=$(ls "$OFFSITE_DIR/$ns"/tasks-*.dump.age | sort | tail -n 1)
  echo "$f"
  "${AGE:-age}" -d -i "$AGE_IDENTITY_FILE" -o "$file" "$f"
fi
diff <(kubectl exec -i -n "$ns" postgres-0 -c postgres --context "$ctx" -- pg_restore --data-only --table=tasks -f - <"$file" | sed -n '/^COPY public.tasks /,/^\\\.$/{//!p}' | sort) \
  <(kubectl exec -n "$ns" postgres-0 -c postgres --context "$ctx" -- psql -X -U postgres -d tasks -tAqc "copy tasks to stdout" | sort) && echo "$ns ok"
