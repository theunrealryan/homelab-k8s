#!/usr/bin/env bash
set -euo pipefail

ctx="${1:-k3d-homelab}"
limit="${DELIVERY_LIMIT_S:-120}"
name="DeliveryTest$$"
work=$(mktemp -d)
trap 'kill "$forward" 2>/dev/null || true; rm -rf "$work"' EXIT

: >"$work/forward"
kubectl port-forward svc/kube-prometheus-stack-alertmanager :9093 -n monitoring --context "$ctx" --address 127.0.0.1 >"$work/forward" 2>&1 &
forward=$!
port=
for _ in $(seq 1 30); do
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$work/forward")
  [ -z "$port" ] || break
  sleep 1
done
[ -n "$port" ] || { cat "$work/forward" >&2; exit 1; }

curl -fsS -o /dev/null --max-time 10 -H 'Content-Type: application/json' "http://127.0.0.1:$port/api/v2/alerts" \
  -d "[{\"labels\":{\"alertname\":\"$name\",\"severity\":\"warning\",\"namespace\":\"tasks-dev\"},\"annotations\":{\"summary\":\"teste de entrega\",\"description\":\"objeto-$name\"}}]"
start=$(date +%s)
until grep -qF "\"description\": \"objeto-$name\"" <<<"$(kubectl logs deploy/alert-sink -n monitoring --context "$ctx" --since=10m --tail=-1)"; do
  if [ $(($(date +%s) - start)) -ge "$limit" ]; then
    echo "FALHOU: o Alertmanager aceitou o alerta $name, mas ele não chegou ao alert-sink com a descrição em $limit s" >&2
    kubectl logs alertmanager-kube-prometheus-stack-alertmanager-0 -n monitoring -c alertmanager --context "$ctx" --tail=20 >&2 || true
    exit 1
  fi
  sleep 2
done
echo "ok: o alerta $name chegou ao alert-sink em $(($(date +%s) - start)) s"
