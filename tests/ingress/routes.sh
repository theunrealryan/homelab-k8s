#!/usr/bin/env bash
set -euo pipefail

ctx="${CONTEXT:-k3d-homelab}"
https="${ROUTES_HTTPS:-https://127.0.0.1:8443}"
http="${ROUTES_HTTP:-http://127.0.0.1:8080}"
limit="${ROUTES_LIMIT_S:-60}"
failed=0

expect_answer() {
  local want="$1" label="$2" host="$3" url="$4" got="" end=$((SECONDS + limit))
  while :; do
    got=$(curl -sk -o /dev/null --max-time 5 -w '%{http_code} %{redirect_url}' -H "Host: $host" "$url") || true
    [ "${got% }" != "$want" ] || break
    if [ "$SECONDS" -ge "$end" ]; then
      echo "FALHOU: $label: esperado '$want' em até $limit s, última resposta '${got% }'" >&2
      return 1
    fi
    sleep 1
  done
  echo "ok: $label: $want"
}

expect_ingress_status() {
  local want="" got="" end=$((SECONDS + limit))
  while :; do
    want=$(kubectl get service traefik -n kube-system --context "$ctx" -o jsonpath='{.status.loadBalancer.ingress[*].ip}')
    got=$(kubectl get ingress "$2" -n "$1" --context "$ctx" -o jsonpath='{.status.loadBalancer.ingress[*].ip}')
    [ -z "$want" ] || [ "$got" != "$want" ] || break
    if [ "$SECONDS" -ge "$end" ]; then
      echo "FALHOU: status do Ingress $1/$2: esperado os IPs do Service do Traefik (${want:-nenhum}), veio '${got:-vazio}'" >&2
      return 1
    fi
    sleep 1
  done
  echo "ok: status do Ingress $1/$2: $got"
}

echo "== rotas: os três Ingress, os dois IngressRoute e um host sem rota"
expect_answer 404 "host sem rota" unrouted.localhost "$https/ready" || failed=1
expect_answer 200 "Ingress do tasks-prod" tasks.localhost "$https/ready" || failed=1
expect_answer 200 "Ingress do tasks-dev" tasks.dev.localhost "$https/ready" || failed=1
expect_answer 200 "Ingress do Grafana" grafana.localhost "$http/api/health" || failed=1
expect_answer "302 https://tasks.localhost:8443/tasks" "IngressRoute do tasks-prod" tasks.localhost "$http/tasks" || failed=1
expect_answer "302 https://tasks.dev.localhost:8443/tasks" "IngressRoute do tasks-dev" tasks.dev.localhost "$http/tasks" || failed=1

echo "== status: o Traefik publica o endereço dele em cada Ingress"
expect_ingress_status tasks-prod tasks-api || failed=1
expect_ingress_status tasks-dev tasks-api || failed=1
expect_ingress_status monitoring kube-prometheus-stack-grafana || failed=1

[ "$failed" -eq 0 ]
