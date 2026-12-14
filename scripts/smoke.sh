#!/usr/bin/env bash
set -euo pipefail

base="${1:-http://127.0.0.1:8080}"
host="${2:-tasks.dev.localhost}"
cacert="${3:-}"
id=""

target=(-H "Host: $host")
if [ -n "$cacert" ]; then
  port="${base##*:}"
  port="${port%%/*}"
  if ! [[ "$port" =~ ^[0-9]+$ ]]; then
    echo "uso com CA: smoke.sh https://127.0.0.1:<porta> <host> <ca.crt>" >&2
    exit 2
  fi
  target=(--cacert "$cacert" --ssl-revoke-best-effort --resolve "$host:$port:127.0.0.1")
  base="https://$host:$port"
fi

call() { curl -fsS --max-time 5 "${target[@]}" -H 'Content-Type: application/json' "$@"; }

cleanup() {
  if [ -n "$id" ]; then
    call -X DELETE "$base/tasks/$id" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

ready=false
for _ in $(seq 1 30); do
  if call "$base/ready" >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 2
done
if [ "$ready" != true ]; then
  echo "smoke falhou: $host/ready não respondeu após 30 tentativas" >&2
  exit 1
fi

call "$base/health"; echo
id=$(call -X POST "$base/tasks" -d '{"title":"smoke test"}' | jq -r .id)
call -X PUT "$base/tasks/$id" -d '{"done":true}' | jq -ce --argjson id "$id" 'select(.id == $id and .done == true)'
call -X DELETE "$base/tasks/$id"; echo
id=""
echo "smoke ok: $host"
