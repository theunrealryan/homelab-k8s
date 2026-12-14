#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: backup.sh <namespace> [contexto]}"
ctx="${2:-k3d-homelab}"
dir="${BACKUP_DIR:-backups}"
out="$dir/$ns-$(date +%Y%m%d-%H%M%S).dump"

mkdir -p "$dir"
trap 'rm -f "$out.partial"' EXIT
kubectl exec -n "$ns" postgres-0 --context "$ctx" -- pg_dump -U postgres -d tasks --format=custom > "$out.partial"
test -s "$out.partial"
mv "$out.partial" "$out"
echo "$out"
