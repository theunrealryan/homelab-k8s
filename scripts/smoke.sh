#!/usr/bin/env bash
set -euo pipefail

base="${1:-http://127.0.0.1:8080}"
host="${2:-tasks.dev.localhost}"
id=""

call() { curl -fsS --max-time 5 -H "Host: $host" -H 'Content-Type: application/json' "$@"; }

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
  echo "smoke falhou: $host/ready não respondeu em 60 s" >&2
  exit 1
fi

call "$base/health"; echo
id=$(call -X POST "$base/tasks" -d '{"title":"smoke test"}' | jq -r .id)
call -X PUT "$base/tasks/$id" -d '{"done":true}'; echo
call "$base/tasks" | jq -e --argjson id "$id" 'any(.[]; .id == $id and .done == true)' >/dev/null
call -X DELETE "$base/tasks/$id"; echo
id=""
echo "smoke ok: $host"
