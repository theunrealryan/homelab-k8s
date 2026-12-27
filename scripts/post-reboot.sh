#!/usr/bin/env bash
set -euo pipefail

ctx="${1:-k3d-homelab}"

no_answer() {
  echo "A API do cluster ainda não respondeu com nós, pods e workloads no contexto $ctx (esperar mais um pouco e rodar de novo)."
  exit 2
}

nodes=$(kubectl get nodes --context "$ctx" --no-headers \
  -o custom-columns='NODE:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status') || no_answer
pods=$(kubectl get pods -A --context "$ctx" --no-headers \
  -o custom-columns='NS:.metadata.namespace,POD:.metadata.name,PHASE:.status.phase,WAITING:.status.containerStatuses[*].state.waiting.reason,INIT:.status.initContainerStatuses[*].state.waiting.reason,READY:.status.conditions[?(@.type=="Ready")].status,CONTAINER:.status.containerStatuses[0].name,STARTED:.status.containerStatuses[0].state.running.startedAt,ENDED:.status.containerStatuses[*].state.terminated.reason') || no_answer
workloads=$(kubectl get deployments,statefulsets,daemonsets -A --context "$ctx" --no-headers \
  -o custom-columns='KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name,WANT:.spec.replicas,HAVE:.status.replicas,AVAILABLE:.status.availableReplicas,DS_WANT:.status.desiredNumberScheduled,DS_HAVE:.status.currentNumberScheduled,UPDATED:.status.updatedReplicas,GEN:.metadata.generation,SEEN:.status.observedGeneration') || no_answer
if [ -z "$nodes" ] || [ -z "$pods" ] || [ -z "$workloads" ]; then no_answer; fi

missing=""
running=""
while read -r node ready; do
  if [ "$ready" != True ]; then missing+="$node: nó com Ready=$ready"$'\n'; fi
  if metrics=$(MSYS_NO_PATHCONV=1 kubectl get --raw "/api/v1/nodes/$node/proxy/metrics/resource" --context "$ctx" --request-timeout=10s); then
    running+=$(grep '^container_start_time_seconds' <<<"$metrics" || true)$'\n'
  else
    missing+="$node: o kubelet não respondeu"$'\n'
  fi
done <<<"$nodes"

missing+=$(TZ=UTC LC_ALL=C awk '
  /^container_start_time_seconds/ { split($1, label, "\""); created[label[4] "/" label[6] "/" label[2]] = int($2); next }
  !NF || $3 == "Succeeded" || $3 == "Failed" || $4 $5 ~ /CreateContainerError/ { next }
  $6 != "True" {
    r = $4 " " $5 " " $9; gsub(/<none>|,/, " ", r); gsub(/^ +| +$/, "", r); gsub(/ +/, " ", r)
    advice = r ~ /CreateContainerConfigError|ImagePull|InvalidImage/ ? ", esperar pode não resolver: ver os eventos do pod" : ""
    print $1 "/" $2 ": " $3 ", ainda não pronto" (r == "" ? "" : " (" r ")") advice
    next
  }
  {
    container = $1 "/" $2 "/" $7; started = $8; gsub(/[-:TZ]/, " ", started)
    if (!(container in created) || mktime(started) < created[container])
      print $1 "/" $2 ": status velho, a API mostra o container de " $8 ", que o kubelet já não roda"
  }' <<<"$running$pods")$'\n'

missing+=$(awk '
  { want = $1 == "DaemonSet" ? $7 : $4; have = $1 == "DaemonSet" ? $8 : $5 }
  have + 0 < want + 0 { printf "%s %s/%s: %d de %d pods criados\n", $1, $2, $3, have, want }
  $1 == "Deployment" && $9 + 0 < want + 0 { printf "%s %s/%s: %d de %d pods na versão atual\n", $1, $2, $3, $9, want }
  $1 == "Deployment" && $3 == "tasks-api" && want + 0 == 0 { printf "%s %s/%s: 0 réplicas pedidas, e esperar não resolve; veja \"Deployment a zero\" em docs/runbooks/tasks-api.md\n", $1, $2, $3 }
  $11 + 0 < $10 + 0 { printf "%s %s/%s: última mudança ainda não processada\n", $1, $2, $3 }
  $2 "/" $3 == "cosign-system/policy-controller-webhook" && $6 + 0 == 0 {
    print "tasks-prod: o status pode estar velho, porque a API recusa atualizá-lo sem réplica disponível do policy-controller-webhook"
  }' <<<"$workloads")

missing=$(grep . <<<"$missing" || true)
if [ -n "$missing" ]; then
  echo "Ainda subindo (esperar mais um pouco e rodar de novo):"
  echo "$missing"
fi

stuck=$(echo "$pods" | awk '$4 $5 ~ /CreateContainerError/ {print $1" "$2}')
if [ -z "$stuck" ]; then
  if [ -n "$missing" ]; then exit 2; fi
  echo "Tudo pronto: $(grep -c . <<<"$nodes") nós e $(grep -c ' Running ' <<<"$pods") pods, com o status conferido em cada kubelet."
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
