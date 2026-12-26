#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio mata nós do cluster e só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
host=tasks.localhost
server=k3d-homelab-server-0
warmup=20
settle=30
down_limit=540
back_limit=600
detection=40
api_error_percent=25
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

retain_volume() {
  local pv
  pv=$(kubectl get pvc "$1" -n tasks-prod --context "$ctx" -o jsonpath='{.spec.volumeName}')
  kubectl patch pv "$pv" --context "$ctx" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
}

volume_node() {
  local pv
  pv=$(kubectl get pvc "$1" -n tasks-prod --context "$ctx" -o jsonpath='{.spec.volumeName}')
  kubectl get pv "$pv" --context "$ctx" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}'
}

everything_back() {
  local rc=1 start="$2"
  while [ $((SECONDS - start)) -lt "$back_limit" ]; do
    rc=0
    timeout 60 bash "$repo/scripts/post-reboot.sh" "$ctx" >"$work/post-reboot" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$(unavailable)" ]; then
      echo "ok: $1: tudo pronto de novo $((SECONDS - start)) s depois de o nó voltar"
      return 0
    fi
    sleep 3
  done
  echo "FALHOU: $1: ainda há o que não voltou $back_limit s depois de o nó voltar:" >&2
  cat "$work/post-reboot" >&2
  unavailable >&2
  return 1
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
  retain_volume data-postgres-0
  kubectl rollout restart deployment/tasks-api -n tasks-prod --context "$ctx"
  bash "$repo/scripts/app-role.sh" tasks-prod "$ctx"
  kubectl rollout status deployment/tasks-api -n tasks-prod --context "$ctx" --timeout=300s
}

evicted() {
  local left
  left=$(kubectl get pods -A --context "$ctx" --request-timeout=5s -o json | jq --arg node "$1" '[.items[]
    | select(.spec.nodeName == $node and .metadata.deletionTimestamp == null and .status.phase == "Running")
    | select(any(.metadata.ownerReferences[]?; .kind == "DaemonSet") | not)] | length') || return 1
  [ "$left" -eq 0 ] || return 1
  [ -n "${3:-}" ] || return 0
  kubectl get deployment "$3" -n "$2" --context "$ctx" --request-timeout=5s -o json |
    jq -e '(.status.availableReplicas // 0) >= .spec.replicas' >/dev/null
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
  local name="$1" victim="$2" ns="${3:-}" app="${4:-}" killed returned start pid
  local log="$work/$name"
  echo "== $name: docker kill no $victim"
  kubectl get pods -n tasks-prod -o wide --context "$ctx"
  python3 "$drill" watch "$ctx" "$log.timeline" &
  pids+=("$!")
  python3 "$drill" traffic "$host" "$work/ca.crt" "node-loss-$name" "$log.traffic" &
  pids+=("$!")
  sleep "$warmup"

  killed=$(date +%s.%N)
  logs+=("$log.traffic" "$killed")
  docker kill "$victim" >/dev/null
  start=$SECONDS
  until evicted "$victim" "$ns" "$app"; do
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
  if [ -n "$app" ]; then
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
  everything_back "$name" "$start" || failed=1
  sleep "$settle"
  for pid in "${pids[@]}"; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "FALHOU: $name: o gerador de tráfego ou o registro dos pods saiu antes do fim" >&2
      failed=1
    fi
  done
  stop_background

  python3 "$drill" report "$name" "$victim" "$killed" "$returned" "$log.traffic" "$log.timeline" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
  if [ "$name" = api ]; then python3 "$drill" ceiling "$log.traffic" "$killed" "$detection" "$api_error_percent" || failed=1; fi
  python3 "$drill" verify "$host" "$work/ca.crt" "${logs[@]}" || failed=1
}

pg() {
  kubectl exec postgres-0 -c postgres -n tasks-prod --context "$ctx" -- psql -X -U postgres -d tasks -v ON_ERROR_STOP=1 -tAqc "$1"
}

node_ready() {
  kubectl get node "$1" --context "$ctx" --request-timeout=5s -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
}

wait_node() {
  local start=$SECONDS
  until [ "$(node_ready "$1" 2>/dev/null)" = "$2" ]; do
    [ $((SECONDS - start)) -lt 180 ] || fail "$1 não chegou a Ready=$2 em 180 s"
    sleep 2
  done
}

tied_to() {
  local pinned
  pinned=$(kubectl get pv --context "$ctx" -o json | jq -c --arg node "$1" '[.items[]
    | select(any(.spec.nodeAffinity.required.nodeSelectorTerms[]?.matchExpressions[]?; .values | index($node)))
    | {ns: .spec.claimRef.namespace, pvc: .spec.claimRef.name}]')
  kubectl get statefulsets -A --context "$ctx" -o json | jq -r --argjson pinned "$pinned" '.items[]
    | .metadata.namespace as $ns | .metadata.name as $name
    | ([.spec.volumeClaimTemplates[]?.metadata.name + "-" + $name + "-0"] + [.spec.template.spec.volumes[]?.persistentVolumeClaim.claimName | values]) as $claims
    | select(any($pinned[]; .ns == $ns and (.pvc as $pvc | $claims | index($pvc))))
    | "StatefulSet \($ns)/\($name):", (if $ns == "tasks-dev" then "Deployment tasks-dev/tasks-api:" else empty end)'
}

replace_dead_node() {
  local victim="$1" revision dump kept after start pinned rest job
  echo "== restore: o $victim morre e não volta; o prod vem do último dump"
  revision=$(kubectl get application tasks-prod -n argocd --context "$ctx" -o jsonpath='{.status.history[-1:].revision}')
  dump=$(BACKUP_DIR="$work" bash "$repo/scripts/backup.sh" tasks-prod "$ctx")
  kept=$(pg "select count(*) from tasks")
  pg "insert into tasks (title) values ('gravada depois do dump')"
  docker kill "$victim" >/dev/null
  start=$SECONDS
  wait_node "$victim" Unknown

  kubectl scale statefulset postgres --replicas=0 -n tasks-prod --context "$ctx"
  kubectl delete node "$victim" --context "$ctx"
  kubectl wait --for=delete pod/postgres-0 -n tasks-prod --context "$ctx" --timeout=180s
  kubectl delete pvc data-postgres-0 -n tasks-prod --context "$ctx" --timeout=120s
  kubectl scale statefulset postgres --replicas=1 -n tasks-prod --context "$ctx"
  kubectl rollout status statefulset/postgres -n tasks-prod --context "$ctx" --timeout=300s
  CONFIRM=tasks-prod BACKUP_DIR="$work" bash "$repo/scripts/restore.sh" tasks-prod "$dump" "$ctx"
  bash "$repo/scripts/backup-role.sh" tasks-prod "$ctx"
  bash "$repo/scripts/smoke.sh" https://127.0.0.1:8443 "$host" "$work/ca.crt"
  echo "== restore: prod de volta $((SECONDS - start)) s depois de o nó morrer, no $(nodes_of tasks-prod postgres)"
  if [ "$(volume_node postgres-backups)" = "$victim" ]; then
    echo "== restore: o PVC de dumps estava no $victim: apagando para o Argo CD criar outro"
    kubectl delete pvc postgres-backups -n tasks-prod --context "$ctx" --timeout=120s
    bash "$repo/scripts/prod-sync.sh" "$revision" "$ctx" --unmerged
  else
    echo "== restore: o PVC de dumps está em outro nó e fica como está"
  fi
  job="depois-da-troca-$(date +%s)"
  kubectl create job "$job" --from=cronjob/postgres-backup -n tasks-prod --context "$ctx"
  kubectl wait --for=condition=complete "job/$job" -n tasks-prod --context "$ctx" --timeout=300s
  retain_volume data-postgres-0
  retain_volume postgres-backups
  kubectl get pv --context "$ctx" -o json |
    jq -r '.items[] | select(.status.phase == "Released" and .spec.claimRef.namespace == "tasks-prod") | .metadata.name' |
    xargs kubectl delete pv --context "$ctx"
  bash "$repo/scripts/prod-preflight.sh" "$revision" "$ctx" data-postgres-0,postgres-backups

  after=$(pg "select count(*) from tasks")
  if [ "$after" != "$kept" ] || [ "$(pg "select count(*) from tasks where title = 'gravada depois do dump'")" != 0 ]; then
    echo "FALHOU: restore: $after tarefas no banco, esperado as $kept do dump" >&2
    failed=1
  else
    echo "ok: restore: as $kept tarefas do dump voltaram, e a gravada depois dele se perdeu"
  fi

  pinned=$(tied_to "$victim")
  start=$SECONDS
  while :; do
    rest=$(unavailable | grep -vF "${pinned:-nenhum}" || true)
    [ -n "$rest" ] || break
    if [ $((SECONDS - start)) -ge 300 ]; then
      echo "FALHOU: restore: sem o $victim, isto deveria estar de pé: $rest" >&2
      failed=1
      break
    fi
    sleep 3
  done
  echo "== restore: o que só volta com o $victim, porque o volume está nele"
  unavailable

  docker start "$victim" >/dev/null
  wait_node "$victim" True
  everything_back restore "$SECONDS" || failed=1
  [ "$(nodes_of tasks-prod postgres)" != "$victim" ] || fail "o Postgres voltou para o $victim"
  echo "ok: restore: o $victim, religado depois, entrou de novo no cluster, e o Postgres ficou no outro nó"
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

place tasks-prod tasks-api "$server" "$database"
place kube-system traefik "$other"
place kube-system coredns "$server" "$database"
lose traefik "$other" kube-system traefik

place kube-system traefik "$server"
place kube-system coredns "$server" "$database"
place tasks-prod tasks-api "$server" "$other"
lose api "$other" tasks-prod tasks-api

place kube-system traefik "$server"
place kube-system coredns "$server" "$other"
place tasks-prod tasks-api "$server" "$other"
lose postgres "$database"

replace_dead_node "$database"

[ "$failed" -eq 0 ]
echo "perda de nó ensaiada em $SECONDS s"
