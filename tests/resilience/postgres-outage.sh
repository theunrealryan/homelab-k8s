#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: postgres-outage.sh <namespace> <url-base> <host> [contexto]}"
base="${2:?uso: postgres-outage.sh <namespace> <url-base> <host> [contexto]}"
host="${3:?uso: postgres-outage.sh <namespace> <url-base> <host> [contexto]}"
ctx="${4:-k3d-homelab}"
rate="${RATE:-5}"
max_duration="${MAX_DURATION:-120}"
warmup="${WARMUP:-5}"
settle="${SETTLE:-5}"
limit="${RECOVERY_LIMIT:-45}"
markers="${MARKERS:-5}"
ready_after="${READY_AFTER_POSTGRES:-6}"
max_latency="${MAX_LATENCY_MS:-5000}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
selector="app.kubernetes.io/name=tasks-api"
run="outage-$(date +%s)"

tmp="$(mktemp -d)"
k6pid=""
watchpid=""
ids=()
cleanup() {
  if [ -n "$watchpid" ]; then
    kill "$watchpid" 2>/dev/null || true
    wait "$watchpid" 2>/dev/null || true
  fi
  if [ -n "$k6pid" ]; then
    kill "$k6pid" 2>/dev/null || true
    wait "$k6pid" 2>/dev/null || true
  fi
  for id in "${ids[@]}"; do
    api -X DELETE "$base/tasks/$id" >/dev/null 2>&1 || true
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

api() { curl -fsS --max-time 5 -H "Host: $host" -H 'Content-Type: application/json' "$@"; }
ready_code() { curl -s -o /dev/null --max-time 3 -w '%{http_code}' -H "Host: $host" "$base/ready" || true; }
now_ms() { date +%s%3N; }
api_pods() {
  kubectl get pods -n "$ns" -l "$selector" --context "$ctx" -o json |
    jq -r '.items[] | "\(.metadata.name) \(.metadata.uid) \([.status.containerStatuses[].restartCount] | add)"' | sort
}
postgres_uid() { kubectl get pod postgres-0 -n "$ns" --context "$ctx" -o jsonpath='{.metadata.uid}'; }
seconds() { awk -v ms="$1" 'BEGIN { printf "%.3f", ms / 1000 }'; }
watch_postgres_ready() {
  while :; do
    uid=$(kubectl get pod postgres-0 -n "$ns" --context "$ctx" -o json 2>/dev/null |
      jq -r --arg old "$pg_before" 'select(.metadata.uid != $old) | select(any(.status.conditions[]?; .type == "Ready" and .status == "True")) | .metadata.uid' || true)
    if [ -n "$uid" ]; then
      now_ms >"$tmp/postgres-ready"
      return
    fi
    sleep 0.2
  done
}

failed=0
bad() {
  echo "falhou: $*" >&2
  failed=1
}

[ "$(ready_code)" = 200 ] || { echo "a API não estava pronta antes da queda" >&2; exit 1; }

pods_before=$(api_pods)
pg_before=$(postgres_uid)
echo "API antes: $pods_before"

declare -A titles
for i in $(seq 1 "$markers"); do
  title="$run-$i"
  id=$(api -X POST "$base/tasks" -d "{\"title\":\"$title\"}" | jq -r .id)
  ids+=("$id")
  titles[$id]="$title"
done
echo "tarefas criadas antes da queda: ${ids[*]}"

k6_address="127.0.0.1:6565"
k6 run --quiet --address "$k6_address" -e "BASE=$base" -e "HOST=$host" -e "RATE=$rate" -e "DURATION=${max_duration}s" -e "PREFIX=load" -e ALLOW_503=1 -e TIMEOUT=15s -e "MAX_LATENCY_MS=$max_latency" -e "SUMMARY_FILE=$tmp/summary.json" "$here/rollout-traffic.js" >"$tmp/k6.log" 2>&1 &
k6pid=$!
start=$(now_ms)
sleep "$warmup"

killed=$(now_ms)
kubectl delete pod postgres-0 -n "$ns" --context "$ctx" --wait=false >/dev/null
echo "t=$(((killed - start) / 1000))s: pod postgres-0 apagado"
watch_postgres_ready &
watchpid=$!

down=""
up=""
streak=0
deadline=$((killed + limit * 1000))
while [ "$(now_ms)" -lt "$deadline" ]; do
  code=$(ready_code)
  at=$(now_ms)
  if [ -z "$down" ]; then
    if [ "$code" != 200 ]; then
      down=$at
      echo "t=$(((at - start) / 1000))s: /ready deixou de responder 200 ($code), $(((at - killed) / 1000)) s depois"
    fi
  elif [ "$code" = 200 ]; then
    if [ "$streak" -eq 0 ]; then
      first_ok=$at
    fi
    streak=$((streak + 1))
    if [ "$streak" -ge 3 ]; then
      up=$first_ok
      break
    fi
  else
    streak=0
  fi
  sleep 0.5
done

if [ -z "$down" ]; then
  bad "o /ready nunca saiu de 200: a queda não foi observada"
elif [ -z "$up" ]; then
  bad "o /ready não voltou a 200 em ${limit}s"
else
  recovery_ms=$((up - killed))
  recovery_s=$((recovery_ms / 1000)).$(printf '%03d' $((recovery_ms % 1000)))
  echo "recuperação: /ready voltou a 200 ${recovery_s} s depois de apagar o pod (limite ${limit} s)"
  echo "t=$(((up - start) / 1000))s: /ready estável"
  for _ in $(seq 1 10); do
    [ -s "$tmp/postgres-ready" ] && break
    sleep 0.2
  done
  if [ ! -s "$tmp/postgres-ready" ]; then
    bad "o pod postgres-0 novo não ficou Ready"
  else
    pg_ready=$(cat "$tmp/postgres-ready")
    after_ms=$((up - pg_ready))
    echo "t=$(((pg_ready - start) / 1000))s: postgres-0 Ready, $(seconds $((pg_ready - killed))) s depois de apagar o pod"
    echo "/ready voltou a 200 $(seconds "$after_ms") s depois de o postgres-0 ficar Ready (limite ${ready_after} s)"
    if [ "$after_ms" -gt $((ready_after * 1000)) ]; then
      bad "o /ready levou $(seconds "$after_ms") s para voltar a 200 depois de o postgres-0 ficar Ready, acima de ${ready_after} s"
    fi
  fi
fi

sleep "$settle"
if ! kill -0 "$k6pid" 2>/dev/null; then
  cat "$tmp/k6.log"
  echo "a carga acabou antes da recuperação mais ${settle}s (teto de ${max_duration}s): aumente MAX_DURATION" >&2
  exit 1
fi
curl -fsS --max-time 5 -X PATCH "http://$k6_address/v1/status" -H 'Content-Type: application/json' \
  -d '{"data":{"type":"status","id":"default","attributes":{"stopped":true}}}' >/dev/null
wait "$k6pid" || true
k6pid=""
echo "t=$((($(now_ms) - start) / 1000))s: carga encerrada"
cat "$tmp/k6.log"
if [ ! -s "$tmp/summary.json" ]; then
  bad "o k6 não gravou o resumo"
else
  cat "$tmp/summary.json"
  echo
  if ! jq -e '.failed | length == 0' "$tmp/summary.json" >/dev/null; then
    bad "houve resposta fora de 2xx e 503, iteração descartada ou latência máxima acima de ${max_latency} ms"
  fi
fi

pods_after=$(api_pods)
echo "API depois: $pods_after"
if [ "$pods_before" != "$pods_after" ]; then
  bad "a API reiniciou ou foi recriada durante a queda do banco"
fi

pg_after=$(postgres_uid)
if [ "$pg_before" = "$pg_after" ]; then
  bad "o pod postgres-0 não foi recriado"
fi

for id in "${ids[@]}"; do
  found=$(api "$base/tasks?limit=1&after=$((id - 1))" | jq -r --argjson id "$id" '.[0] | select(.id == $id) | .title')
  if [ "$found" != "${titles[$id]}" ]; then
    bad "a tarefa $id (${titles[$id]}) não voltou depois da queda: '$found'"
  fi
done
[ "$failed" -eq 0 ]
echo "banco apagado sob carga: nenhuma resposta fora de 2xx e 503, latência máxima abaixo de ${max_latency} ms, API sem reinício, ${#ids[@]} tarefas preservadas"
