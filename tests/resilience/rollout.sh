#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: rollout.sh <namespace> <overlay> <url-base> <host> [contexto]}"
overlay="${2:?uso: rollout.sh <namespace> <overlay> <url-base> <host> [contexto]}"
base="${3:?uso: rollout.sh <namespace> <overlay> <url-base> <host> [contexto]}"
host="${4:?uso: rollout.sh <namespace> <overlay> <url-base> <host> [contexto]}"
ctx="${5:-k3d-homelab}"
rate="${RATE:-20}"
duration="${DURATION:-50}"
warmup="${WARMUP:-10}"
settle="${SETTLE:-5}"
new_name="${NEW_NAME:-tasks-api}"
new_tag="${NEW_TAG:-dev}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
kustomization="$overlay/kustomization.yaml"
selector="app.kubernetes.io/name=tasks-api"

tmp="$(mktemp -d)"
k6pid=""
cleanup() {
  if [ -n "$k6pid" ]; then
    kill "$k6pid" 2>/dev/null || true
    wait "$k6pid" 2>/dev/null || true
  fi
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

k6 run --quiet -e "BASE=$base" -e "HOST=$host" -e "RATE=$rate" -e "DURATION=${duration}s" -e "PREFIX=rollout" "$here/traffic.js" >"$tmp/k6.log" 2>&1 &
k6pid=$!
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
  for _ in $(seq 1 120); do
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

sleep "$settle"
rc=0
wait "$k6pid" || rc=$?
k6pid=""
cat "$tmp/k6.log"

if [ $((gone + settle)) -ge "$duration" ]; then
  echo "a carga de ${duration}s acabou antes do fim do rollout (${gone}s + ${settle}s): aumente DURATION" >&2
  exit 1
fi

after=$(pods)
if ! jq -e --arg img "$new_name:$new_tag" '[.items[].spec.containers[] | select(.name == "api") | .image | endswith($img)] | all' <<<"$after" >/dev/null; then
  echo "algum pod da API não roda $new_name:$new_tag" >&2
  exit 1
fi

if [ "$rc" -ne 0 ]; then
  echo "k6 terminou com $rc: houve resposta fora de 2xx durante o rollout" >&2
  exit "$rc"
fi
echo "rollout de $digest para $new_name:$new_tag sem nenhuma requisição com falha"
