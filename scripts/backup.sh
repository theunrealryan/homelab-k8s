#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: backup.sh <namespace> [contexto]}"
ctx="${2:-k3d-homelab}"
dir="${BACKUP_DIR:-backups}"
out="$dir/$ns-$(date +%Y%m%d-%H%M%S).dump"

mkdir -p "$dir"
trap 'rm -f "$out.partial"' EXIT
kubectl exec -n "$ns" postgres-0 --context "$ctx" -- pg_dump -U postgres -d tasks --format=custom > "$out.partial"
kubectl exec -i -n "$ns" postgres-0 --context "$ctx" -- sh -c 'pg_restore -f - >/dev/null' <"$out.partial" || {
  echo "não foi possível reler o dump inteiro, e ele foi descartado; confira o espaço em disco de $dir" >&2
  exit 1
}
mv "$out.partial" "$out"
echo "$out"
