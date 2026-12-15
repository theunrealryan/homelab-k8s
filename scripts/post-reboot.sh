#!/usr/bin/env bash
set -euo pipefail

ctx="${1:-k3d-homelab}"

pods=$(kubectl get pods -A --context "$ctx" --no-headers \
  -o custom-columns='NS:.metadata.namespace,POD:.metadata.name,PHASE:.status.phase,WAITING:.status.containerStatuses[*].state.waiting.reason,INIT:.status.initContainerStatuses[*].state.waiting.reason')

stuck=$(echo "$pods" | awk '$4 $5 ~ /CreateContainerError/ {print $1" "$2}')
other=$(echo "$pods" | awk '$4 $5 !~ /CreateContainerError/ { r=$4" "$5; gsub(/<none>|,/, " ", r); gsub(/^ +| +$/, "", r); if (r != "" || ($3 != "Running" && $3 != "Succeeded")) print $1"/"$2" "$3" "r }')

if [ -n "$other" ]; then
  echo "Pods ainda se recuperando (esperar mais um pouco):"
  echo "$other"
fi

if [ -z "$stuck" ]; then
  echo "Nenhum pod preso em CreateContainerError."
  exit 0
fi

echo "Pods presos em CreateContainerError. Conferir o evento e recriar cada um:"
echo "$stuck" | while read -r ns pod; do
  events=$(kubectl get events -n "$ns" --context "$ctx" --field-selector "involvedObject.name=$pod,type=Warning" \
    -o custom-columns=MSG:.message --no-headers || true)
  reason=$(grep -m1 -o 'failed to reserve container name' <<<"$events" || true)
  echo "  $ns/$pod ${reason:+($reason)}"
  echo "    kubectl delete pod -n $ns $pod --context $ctx"
done
exit 1
