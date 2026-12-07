#!/usr/bin/env bash
set -euo pipefail

base="${1:-http://127.0.0.1:8080}"
host="${2:-tasks.dev.localhost}"

call() { curl -fsS -H "Host: $host" -H 'Content-Type: application/json' "$@"; }

for _ in $(seq 1 30); do
  call "$base/ready" >/dev/null 2>&1 && break
  sleep 2
done

call "$base/health"; echo
id=$(call -X POST "$base/tasks" -d '{"title":"smoke test"}' | jq -r .id)
call -X PUT "$base/tasks/$id" -d '{"done":true}'; echo
call "$base/tasks" | jq -e --argjson id "$id" 'any(.[]; .id == $id and .done == true)' >/dev/null
call -X DELETE "$base/tasks/$id"; echo
echo "smoke ok: $host"
