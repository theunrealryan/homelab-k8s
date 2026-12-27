#!/usr/bin/env bash
set -euo pipefail

ctx="${CONTEXT:-k3d-homelab}"
entry="${ACCESS_LOG_ENTRY:-https://127.0.0.1:8443}"
limit="${ACCESS_LOG_LIMIT_S:-90}"
mark="access-log-$$"
work=$(mktemp -d)
replicas=""
forward=""

restore() {
  [ -z "$replicas" ] || kubectl scale deployment/tasks-api -n tasks-dev --context "$ctx" --replicas="$replicas" >/dev/null || true
  [ -z "$forward" ] || kill "$forward" 2>/dev/null || true
  rm -rf "$work"
}
trap restore EXIT

get() { curl -sk -o /dev/null --max-time 5 -w '%{http_code} %{time_total}' -H 'Host: tasks.dev.localhost' "$entry/tasks?$1"; }
lines() {
  curl -fsSG --max-time 10 "http://127.0.0.1:$port/loki/api/v1/query_range" \
    --data-urlencode "query={namespace=\"kube-system\", container=\"traefik\"} |= \"$1\" | json | line_format \"{{.DownstreamStatus}} {{.RequestMethod}} {{.RequestHost}}{{.RequestPath}} {{.ServiceName}}\"" \
    --data-urlencode since=15m | jq -r '.data.result[].values[][1]'
}

echo "== uma resposta 200 rápida no dev, para não ser registrada"
fast=""
for n in $(seq 1 20); do
  answer=$(get "$mark-fast-$n") || true
  if [ "${answer% *}" = 200 ] && awk -v t="${answer#* }" 'BEGIN {exit !(t < 0.2)}'; then
    fast="$mark-fast-$n"
    break
  fi
done
[ -n "$fast" ] || { echo "FALHOU: nenhuma de 20 respostas do dev foi 200 em menos de 200 ms, a última foi '$answer'" >&2; exit 1; }

echo "== API do dev em zero réplicas, para o Traefik responder 503"
replicas=$(kubectl get deployment tasks-api -n tasks-dev --context "$ctx" -o jsonpath='{.spec.replicas}')
kubectl scale deployment/tasks-api -n tasks-dev --context "$ctx" --replicas=0
end=$((SECONDS + limit))
until answer=$(get "$mark-down" || true) && [ "${answer% *}" = 503 ]; do
  [ "$SECONDS" -lt "$end" ] || { echo "FALHOU: sem 503 em $limit s, a última resposta foi '$answer'" >&2; exit 1; }
  sleep 1
done
kubectl scale deployment/tasks-api -n tasks-dev --context "$ctx" --replicas="$replicas"
kubectl rollout status deployment/tasks-api -n tasks-dev --context "$ctx" --timeout=120s
replicas=""

kubectl port-forward svc/loki :3100 -n monitoring --context "$ctx" --address 127.0.0.1 >"$work/forward" 2>&1 &
forward=$!
port=""
for _ in $(seq 1 30); do
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$work/forward")
  [ -z "$port" ] || break
  sleep 1
done
[ -n "$port" ] || { cat "$work/forward" >&2; exit 1; }

echo "== o 503 no Loki"
end=$((SECONDS + limit))
until found=$(grep -m 1 "^503 GET tasks.dev.localhost/tasks?$mark-down " <<<"$(lines "$mark-down")"); do
  [ "$SECONDS" -lt "$end" ] || { echo "FALHOU: o 503 do Traefik não chegou ao Loki em $limit s" >&2; exit 1; }
  sleep 3
done
echo "ok: registrado: $found"

logged=$(lines "$fast")
[ -z "$logged" ] || { echo "FALHOU: a resposta rápida foi registrada: $logged" >&2; exit 1; }
echo "ok: a resposta 200 rápida, feita antes, não foi registrada"
