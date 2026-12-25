#!/usr/bin/env bash
set -euo pipefail

ctx="${CONTEXT:-k3d-homelab}"
ns="${MONITORING_NAMESPACE:-monitoring}"
prom_port="${SIGNALS_PROMETHEUS_PORT:-29090}"
loki_port="${SIGNALS_LOKI_PORT:-23100}"
entry="${SIGNALS_ENTRY:-https://127.0.0.1:8443}"
here=$(cd "$(dirname "$0")" && pwd)
python_bin=$(command -v python3 || command -v python)
pids=()
trap 'kill "${pids[@]}" 2>/dev/null || true' EXIT

forward() {
  kubectl port-forward "svc/$1" "$3:$2" -n "$ns" --context "$ctx" >/dev/null &
  pids+=($!)
}

wait_ready() {
  for _ in $(seq 1 30); do
    curl -fsS --max-time 2 "$1" >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "sem resposta em $1 depois de 30 s" >&2
  return 1
}

for host in tasks.localhost tasks.dev.localhost; do
  curl -fsSk --max-time 5 -o /dev/null -H "Host: $host" "$entry/tasks"
done

forward kube-prometheus-stack-prometheus 9090 "$prom_port"
forward loki 3100 "$loki_port"
wait_ready "http://127.0.0.1:$prom_port/-/ready"
wait_ready "http://127.0.0.1:$loki_port/ready"

SIGNALS_PROMETHEUS_URL="http://127.0.0.1:$prom_port" SIGNALS_LOKI_URL="http://127.0.0.1:$loki_port" \
  "$python_bin" "$here/check.py"
