#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: rollout.sh <namespace> <overlay> <url-base> <host> [contexto]}"
overlay="${2:?uso: rollout.sh <namespace> <overlay> <url-base> <host> [contexto]}"
base="${3:?uso: rollout.sh <namespace> <overlay> <url-base> <host> [contexto]}"
host="${4:?uso: rollout.sh <namespace> <overlay> <url-base> <host> [contexto]}"
ctx="${5:-k3d-homelab}"
rate="${RATE:-20}"
max_duration="${MAX_DURATION:-120}"
warmup="${WARMUP:-10}"
settle="${SETTLE:-5}"
new_name="${NEW_NAME:-tasks-api}"
new_tag="${NEW_TAG:-dev}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
kustomization="$overlay/kustomization.yaml"
selector="app.kubernetes.io/name=tasks-api"

tmp="$(mktemp -d)"
k6pid=""
followers=()
cleanup() {
  if [ -n "$k6pid" ]; then
    kill "$k6pid" 2>/dev/null || true
    wait "$k6pid" 2>/dev/null || true
  fi
  for pid in "${followers[@]}"; do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

pods() { kubectl get pods -n "$ns" -l "$selector" --context "$ctx" -o json; }

digest=$(yq '.images[0].digest' "$kustomization")
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "o overlay não fixa um digest: $digest" >&2; exit 1; }

before=$(pods)
old_pods=$(jq -r '.items[].metadata.name' <<<"$before")
[ -n "$old_pods" ] || { echo "nenhum pod da API em $ns" >&2; exit 1; }
if ! jq -e --arg d "$digest" '[.items[].status.containerStatuses[] | select(.name == "api") | .imageID | endswith($d)] | all' <<<"$before" >/dev/null; then
  echo "algum pod da API não roda o digest promovido $digest:" >&2
  jq -r '.items[].status.containerStatuses[] | select(.name == "api") | .imageID' <<<"$before" >&2
  exit 1
fi
echo "antes: $(echo "$old_pods" | wc -l) pod(s) na imagem promovida $digest"
kubectl get deployment tasks-api -n "$ns" --context "$ctx" -o jsonpath='estratégia: {.spec.strategy.rollingUpdate}{"\n"}'

curl -fsS --max-time 5 -H "Host: $host" "$base/ready" >/dev/null

start=$(date +%s)
elapsed() { echo $(($(date +%s) - start)); }

k6_address="127.0.0.1:6565"
k6 run --quiet --address "$k6_address" -e "BASE=$base" -e "HOST=$host" -e "RATE=$rate" -e "DURATION=${max_duration}s" -e "PREFIX=rollout" -e "SUMMARY_FILE=$tmp/summary.json" "$here/rollout-traffic.js" >"$tmp/k6.log" 2>&1 &
k6pid=$!
for pod in $old_pods; do
  kubectl logs -f "$pod" -n "$ns" -c api --context "$ctx" >"$tmp/old-$pod.log" 2>&1 &
  followers+=("$!")
done
sleep "$warmup"

yq -i '.images = [{"name": "tasks-api", "newName": "'"$new_name"'", "newTag": "'"$new_tag"'"}]' "$kustomization"
rendered=$(kubectl kustomize "$overlay")
grep -E '^ +image: ' <<<"$rendered" | sort -u
grep -qE "^ +image: ${new_name}:${new_tag}\$" <<<"$rendered"

echo "t=$(elapsed)s: aplicando a imagem do build"
kubectl apply -k "$overlay" --context "$ctx" >/dev/null
kubectl rollout status deployment/tasks-api -n "$ns" --context "$ctx" --timeout=120s
echo "t=$(elapsed)s: rollout concluído"

for pod in $old_pods; do
  for _ in $(seq 1 90); do
    kubectl get pod "$pod" -n "$ns" --context "$ctx" >/dev/null 2>&1 || break
    sleep 1
  done
  if kubectl get pod "$pod" -n "$ns" --context "$ctx" >/dev/null 2>&1; then
    echo "o pod antigo $pod não terminou" >&2
    exit 1
  fi
done
gone=$(elapsed)
echo "t=${gone}s: pod(s) antigo(s) encerrado(s)"

kubectl logs -n "$ns" -l "$selector" -c migrate --context "$ctx" --tail=3

sleep 1
for pod in $old_pods; do
  echo "log do pod antigo $pod, sem os acessos:"
  grep -vE 'Grafana k6|kube-probe' "$tmp/old-$pod.log" | tail -n 15 || true
done

sleep "$settle"
if ! kill -0 "$k6pid" 2>/dev/null; then
  cat "$tmp/k6.log"
  echo "a carga acabou antes do fim do rollout (teto de ${max_duration}s, rollout até ${gone}s): aumente MAX_DURATION" >&2
  exit 1
fi
curl -fsS --max-time 5 -X PATCH "http://$k6_address/v1/status" -H 'Content-Type: application/json' \
  -d '{"data":{"type":"status","id":"default","attributes":{"stopped":true}}}' >/dev/null
wait "$k6pid" || true
k6pid=""
echo "t=$(elapsed)s: carga encerrada"
cat "$tmp/k6.log"

after=$(pods)
if ! jq -e --arg img "$new_name:$new_tag" '[.items[].spec.containers[] | select(.name == "api") | .image | endswith($img)] | all' <<<"$after" >/dev/null; then
  echo "algum pod da API não roda $new_name:$new_tag" >&2
  exit 1
fi

[ -s "$tmp/summary.json" ] || { echo "o k6 não gravou o resumo" >&2; exit 1; }
cat "$tmp/summary.json"; echo
if ! jq -e '.failed | length == 0' "$tmp/summary.json" >/dev/null; then
  echo "houve resposta fora de 2xx ou iteração descartada durante o rollout" >&2
  exit 1
fi
echo "rollout de $digest para $new_name:$new_tag sem nenhuma requisição com falha"
