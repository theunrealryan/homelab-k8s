#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio mata nós do cluster e só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
host=tasks.localhost
server=k3d-homelab-server-0
warmup="${NODE_LOSS_WARMUP_S:-20}"
settle="${NODE_LOSS_SETTLE_S:-30}"
down_limit="${NODE_LOSS_DOWN_LIMIT_S:-540}"
back_limit="${NODE_LOSS_BACK_LIMIT_S:-600}"
repo=$(cd "$(dirname "$0")/../.." && pwd)
drill="$repo/tests/node-loss/drill.py"
work=$(mktemp -d)
pids=()
logs=()
failed=0

stop_background() {
  for pid in "${pids[@]}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  pids=()
}
trap 'stop_background; rm -rf "$work"' EXIT

fail() {
  echo "FALHOU: $*" >&2
  exit 1
}

selector() {
  case "$1" in
    coredns) echo k8s-app=kube-dns ;;
    *) echo "app.kubernetes.io/name=$1" ;;
  esac
}

nodes_of() {
  kubectl get pods -n "$1" -l "$(selector "$2")" --context "$ctx" -o json |
    jq -r '.items[] | select(.metadata.deletionTimestamp == null and (.status.phase == "Running" or .status.phase == "Pending")) | .spec.nodeName // "-"'
}

placed() {
  local ns="$1" app="$2" found node
  shift 2
  found=$(nodes_of "$ns" "$app" | sort)
  [ -n "$found" ] || return 1
  while read -r node; do
    [[ " $* " == *" $node "* ]] || return 1
  done <<<"$found"
  [ "$(wc -l <<<"$found")" -eq 1 ] || [ "$(uniq <<<"$found" | wc -l)" -eq "$#" ]
}

place() {
  local ns="$1" app="$2" node
  shift 2
  if placed "$ns" "$app" "$@"; then return 0; fi
  echo "movendo $ns/$app para: $*"
  for node in "${nodes[@]}"; do
    [[ " $* " == *" $node "* ]] || kubectl cordon "$node" --context "$ctx" >/dev/null
  done
  for _ in 1 2 3; do
    kubectl delete pod -n "$ns" -l "$(selector "$app")" --context "$ctx" --timeout=120s >/dev/null
    kubectl rollout status "deployment/$app" -n "$ns" --context "$ctx" --timeout=180s >/dev/null
    if placed "$ns" "$app" "$@"; then break; fi
  done
  for node in "${nodes[@]}"; do
    kubectl uncordon "$node" --context "$ctx" >/dev/null
  done
  placed "$ns" "$app" "$@" || fail "$ns/$app não ficou em: $*"
}

move_postgres_off_server() {
  echo "o volume do Postgres do prod nasceu no $server: criando outro num agente"
  kubectl scale statefulset/postgres --replicas=0 -n tasks-prod --context "$ctx"
  kubectl wait --for=delete pod/postgres-0 -n tasks-prod --context "$ctx" --timeout=120s
  kubectl delete pvc data-postgres-0 -n tasks-prod --context "$ctx" --timeout=120s
  kubectl cordon "$server" --context "$ctx"
  kubectl scale statefulset/postgres --replicas=1 -n tasks-prod --context "$ctx"
  kubectl rollout status statefulset/postgres -n tasks-prod --context "$ctx" --timeout=300s
  kubectl uncordon "$server" --context "$ctx"
  kubectl rollout restart deployment/tasks-api -n tasks-prod --context "$ctx"
  bash "$repo/scripts/app-role.sh" tasks-prod "$ctx"
  kubectl rollout status deployment/tasks-api -n tasks-prod --context "$ctx" --timeout=300s
}

evicted() {
  local left ns app
  left=$(kubectl get pods -A --context "$ctx" --request-timeout=5s -o json | jq --arg node "$1" '[.items[]
    | select(.spec.nodeName == $node and .metadata.deletionTimestamp == null and .status.phase == "Running")
    | select(any(.metadata.ownerReferences[]?; .kind == "DaemonSet") | not)] | length') || return 1
  [ "$left" -eq 0 ] || return 1
  while read -r ns app; do
    kubectl get deployment "$app" -n "$ns" --context "$ctx" --request-timeout=5s -o json |
      jq -e '(.status.availableReplicas // 0) >= .spec.replicas' >/dev/null || return 1
  done <<<"$2"
}

unavailable() {
  kubectl get deployments,statefulsets -A --context "$ctx" -o json | jq -r '.items[]
    | select((.status.availableReplicas // 0) < .spec.replicas)
    | "\(.kind) \(.metadata.namespace)/\(.metadata.name): \(.status.availableReplicas // 0) de \(.spec.replicas)"'
}

ready_code() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert "$work/ca.crt" --resolve "$host:8443:127.0.0.1" "https://$host:8443/ready" || true
}

serves_without_the_node() {
  for _ in 1 2 3; do
    [ "$(ready_code)" = 200 ] && return 0
    sleep 2
  done
  return 1
}

balancer_errors() {
  echo "erros do load balancer do k3d desde a morte do nó às $(date -u -d "@$1" +%T):"
  docker logs --since "$1" k3d-homelab-serverlb 2>&1 | awk '
    match($0, /no live upstreams|upstream timed out|connect\(\) failed \([0-9]+: [^)]*\)/) {
      what = substr($0, RSTART, RLENGTH); count[what]++; last[what] = $2
      if (!(what in first)) first[what] = $2
    }
    END { for (what in count) print "  " what ": " count[what] ", de " first[what] " a " last[what] }'
}

lose() {
  local name="$1" victim="$2" movable="$3" killed returned rc start
  local log="$work/$name"
  echo "== $name: docker kill no $victim"
  kubectl get pods -n tasks-prod -o wide --context "$ctx"
  python3 "$drill" watch "$ctx" "$log.timeline" &
  pids+=("$!")
  python3 "$drill" traffic "$host" "$work/ca.crt" "node-loss-$name" "$log.traffic" &
  pids+=("$!")
  logs+=("$log.traffic")
  sleep "$warmup"

  killed=$(date +%s.%N)
  docker kill "$victim" >/dev/null
  start=$SECONDS
  until evicted "$victim" "$movable"; do
    if [ $((SECONDS - start)) -ge "$down_limit" ]; then
      echo "FALHOU: $name: os pods do $victim não foram todos despejados e recriados em $down_limit s" >&2
      failed=1
      break
    fi
    sleep 3
  done
  sleep "$settle"
  echo "== $name: o que segue indisponível com o nó fora há $((SECONDS - start)) s"
  unavailable
  kubectl get pods -A --field-selector "spec.nodeName=$victim" --context "$ctx"

  balancer_errors "$killed"
  if [ "$name" != postgres ]; then
    if serves_without_the_node; then
      echo "ok: $name: prod responde 200 no /ready com o nó ainda fora"
    else
      echo "FALHOU: $name: prod não responde 200 no /ready com o nó fora há $((SECONDS - start)) s" >&2
      failed=1
    fi
  fi

  returned=$(date +%s.%N)
  docker start "$victim" >/dev/null
  start=$SECONDS
  rc=1
  while [ $((SECONDS - start)) -lt "$back_limit" ]; do
    rc=0
    timeout 60 bash "$repo/scripts/post-reboot.sh" "$ctx" >"$work/post-reboot" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$(unavailable)" ]; then break; fi
    rc=1
    sleep 3
  done
  if [ "$rc" -eq 0 ]; then
    echo "ok: $name: tudo pronto de novo $((SECONDS - start)) s depois de o nó voltar"
  else
    echo "FALHOU: $name: ainda há o que não voltou $back_limit s depois de o nó voltar:" >&2
    cat "$work/post-reboot" >&2
    unavailable >&2
    failed=1
  fi
  sleep "$settle"
  stop_background

  python3 "$drill" report "$name" "$victim" "$killed" "$returned" "$log.traffic" "$log.timeline" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
  python3 "$drill" verify "$host" "$work/ca.crt" "${logs[@]}" || failed=1
}

kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"
mapfile -t nodes < <(kubectl get nodes --context "$ctx" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
[ "${#nodes[@]}" -eq 3 ] || fail "esperado 3 nós, vieram ${#nodes[@]}"

echo "== colocação que o bootstrap deixou"
kubectl get pods -A -o wide --context "$ctx" | awk '{print $1, $2, $4, $(NF-2)}' | column -t

if [ "$(nodes_of tasks-prod postgres)" = "$server" ]; then move_postgres_off_server; fi
database=$(nodes_of tasks-prod postgres)
for node in "${nodes[@]}"; do
  if [ "$node" != "$server" ] && [ "$node" != "$database" ]; then other=$node; fi
done
echo "== Postgres do prod no $database; o outro agente é o $other"

ingress='kube-system traefik
kube-system coredns'
everything="$ingress
tasks-prod tasks-api"

place tasks-prod tasks-api "$server" "$database"
place kube-system traefik "$other"
place kube-system coredns "$server" "$database"
lose traefik "$other" "$everything"

place kube-system traefik "$server"
place kube-system coredns "$server" "$database"
place tasks-prod tasks-api "$server" "$other"
lose api "$other" "$everything"

place kube-system traefik "$server"
place kube-system coredns "$server" "$other"
place tasks-prod tasks-api "$server" "$other"
lose postgres "$database" "$ingress"

[ "$failed" -eq 0 ]
echo "perda de nó ensaiada em $SECONDS s"
