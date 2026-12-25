#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
state="$work/state"
out="$work/out.txt"
rc=0
fails=0

mkdir -p "$work/bin"

cat >"$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
reply() {
  if [ ! -e "$STUB/$1" ]; then echo "simulado: sem resposta para $1" >&2; exit 1; fi
  cat "$STUB/$1"
}
case "$*" in
  "get nodes "*'READY:.status.conditions[?(@.type=="Ready")].status'*) reply nodes ;;
  "get pods "*'READY:.status.conditions[?(@.type=="Ready")].status'*) reply pods ;;
  "get deployments,statefulsets,daemonsets "*) reply workloads ;;
  "get --raw /api/v1/nodes/"*"/proxy/metrics/resource "*) node="${3#/api/v1/nodes/}"; reply "kubelet-${node%%/*}" ;;
  "get events "*) echo 'Error: failed to reserve container name "postgres_postgres-0_tasks-prod": name is reserved' ;;
  *' up{job="monitoring/traefik"} == 1') reply up ;;
  *' tasks_api:requests:rate5m{namespace="tasks-prod"}') reply requests ;;
  *' ALERTS{'*'severity="critical"}') reply fast ;;
  *' ALERTS{'*'severity="warning"}') reply slow ;;
  "get clusterimagepolicy postgres-provenance "*glob*) reply globs ;;
  "get clusterimagepolicy postgres-provenance "*mode*) reply mode ;;
  "get namespace tasks-prod "*) reply label ;;
  "get pv "*) reply volumes ;;
  "get application tasks-prod "*) reply app ;;
  "patch application tasks-prod "*)
    payload="${!#}"
    echo "$payload" >>"$STUB/patches"
    if [ ! -e "$STUB/lost" ]; then
      jq --argjson p "$payload" '.operation = null | $p[-1].value as $v | if $p[-1].path == "/operation"
        then .status.operationState = {phase: "Succeeded", startedAt: "2026-01-02T10:00:00Z", message: "ok", operation: $v, syncResult: {revision: $v.sync.revision, resources: [{kind: "ConfigMap", name: "antigo", status: "Pruned"}, {kind: "Service", name: "postgres", status: "Synced"}]}}
        else .status.operationState += {phase: "Failed", message: "Operation terminated"} end' "$STUB/app" >"$STUB/app.new"
      mv "$STUB/app.new" "$STUB/app"
    fi
    ;;
  *) echo "simulado: chamada desconhecida: kubectl $*" >&2; exit 1 ;;
esac
EOF

cat >"$work/bin/git" <<'EOF'
#!/usr/bin/env bash
cat "$STUB/manifest"
EOF

cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
test -e "$STUB/attested"
EOF
chmod +x "$work/bin/kubectl" "$work/bin/git" "$work/bin/gh"

verdict() {
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: esperado $2, obtido $3"; fails=$((fails + 1)); fi
}

run() {
  rc=0
  env -u SLO_GATE_REASON TZ=BRT3 PATH="$work/bin:$PATH" STUB="$state" "$@" >"$out" 2>&1 || rc=$?
}

says() { grep -cF -- "$1" "$out" || true; }

row() {
  { grep -v "^$2 " "$state/$1" || true; echo "$2 $3"; } >"$state/new"
  mv "$state/new" "$state/$1"
}

drop() {
  { grep -vF -- "$2" "$state/$1" || true; } >"$state/new"
  mv "$state/new" "$state/$1"
}

cluster_up() {
  rm -rf "$state"
  mkdir -p "$state"
  cat >"$state/nodes" <<'EOF'
agent-0 True
server-0 True
EOF
  cat >"$state/pods" <<'EOF'
kube-system coredns-0 Running <none> <none> True coredns 2026-01-02T10:00:05Z <none>
monitoring grafana-0 Running <none> <none> True grafana 2026-01-02T10:00:07Z <none>
tasks-prod postgres-0 Running <none> <none> True postgres 2026-01-02T10:00:09Z <none>
tasks-prod postgres-backup-1 Succeeded <none> <none> False backup <none> Completed
tasks-dev postgres-backup-2 Failed <none> <none> False backup <none> Error
EOF
  cat >"$state/workloads" <<'EOF'
Deployment kube-system coredns 1 1 1 <none> <none> 1 1 1
Deployment argocd argocd-applicationset-controller 0 <none> <none> <none> <none> <none> 1 1
Deployment cosign-system policy-controller-webhook 2 2 2 <none> <none> 2 1 1
StatefulSet monitoring grafana 1 1 1 <none> <none> 1 1 1
StatefulSet tasks-prod postgres 1 1 1 <none> <none> 1 1 1
DaemonSet node-exporter node-exporter <none> <none> <none> 2 2 <none> 1 1
EOF
  cat >"$state/kubelet-server-0" <<'EOF'
# TYPE container_start_time_seconds gauge
container_start_time_seconds{container="coredns",namespace="kube-system",pod="coredns-0"} 1.7673480056844e+09
node_cpu_usage_seconds_total 4021.5 1767348020000
EOF
  cat >"$state/kubelet-agent-0" <<'EOF'
# TYPE container_start_time_seconds gauge
container_start_time_seconds{container="grafana",namespace="monitoring",pod="grafana-0"} 1.7673480061203e+09
container_start_time_seconds{container="sidecar",namespace="monitoring",pod="grafana-0"} 1.7673480309999e+09
container_start_time_seconds{container="postgres",namespace="tasks-prod",pod="postgres-0"} 1.7673480087874e+09
EOF
}

post_reboot() { run bash "$repo/scripts/post-reboot.sh" ctx; }

cluster_up
post_reboot
verdict "post-reboot com tudo pronto sai com 0" 0 "$rc"
verdict "post-reboot com tudo pronto não lista os jobs terminados" 0 "$(says postgres-backup)"

cluster_up
row pods "tasks-prod postgres-0" "Running <none> <none> False postgres <none> Unknown"
post_reboot
verdict "container terminado com o pod em Running sai com 2" 2 "$rc"
verdict "container terminado com o pod em Running aparece na lista" 1 "$(says tasks-prod/postgres-0)"

cluster_up
rm "$state/kubelet-agent-0"
post_reboot
verdict "kubelet sem resposta e pods Ready na API sai com 2" 2 "$rc"
verdict "kubelet sem resposta aparece na lista" 1 "$(says 'agent-0: o kubelet não respondeu')"

cluster_up
drop kubelet-agent-0 'pod="postgres-0"'
post_reboot
verdict "Ready antigo, com o container ainda não recriado, sai com 2" 2 "$rc"
verdict "Ready antigo, com o container ainda não recriado, aparece na lista" 1 "$(says tasks-prod/postgres-0)"

cluster_up
row pods "tasks-prod postgres-0" "Running <none> <none> True postgres 2026-01-02T09:59:50Z <none>"
post_reboot
verdict "Ready antigo, com o container já recriado, sai com 2" 2 "$rc"
verdict "Ready antigo, com o container já recriado, mostra a data velha" 1 "$(says 2026-01-02T09:59:50Z)"

cluster_up
row nodes agent-0 False
post_reboot
verdict "nó fora de Ready sai com 2" 2 "$rc"

cluster_up
drop pods "tasks-prod postgres-0"
row workloads "StatefulSet tasks-prod postgres" "1 0 0 <none> <none> <none> 1 1"
post_reboot
verdict "StatefulSet sem o pod criado sai com 2" 2 "$rc"
verdict "StatefulSet sem o pod criado aparece na lista" 1 "$(says 'tasks-prod/postgres: 0 de 1')"

cluster_up
row workloads "DaemonSet node-exporter node-exporter" "<none> <none> <none> 2 1 <none> 1 1"
post_reboot
verdict "DaemonSet com um pod a menos sai com 2" 2 "$rc"

cluster_up
row workloads "Deployment cosign-system policy-controller-webhook" "2 2 <none> <none> <none> 2 1 1"
post_reboot
verdict "policy-controller-webhook sem réplica disponível sai com 2 com todos os pods Ready" 2 "$rc"
verdict "policy-controller-webhook sem réplica disponível avisa do status do tasks-prod" 1 "$(says 'tasks-prod: o status pode estar velho')"

cluster_up
row pods "tasks-prod postgres-0" "Running CreateContainerError <none> False postgres <none> <none>"
row pods "monitoring grafana-0" "Running <none> <none> False grafana <none> Unknown"
post_reboot
verdict "pod preso sai com 1 mesmo com outros subindo" 1 "$rc"
verdict "pod preso sai com o comando de recriar" 1 "$(says 'kubectl delete pod -n tasks-prod postgres-0 --context ctx')"
verdict "pod preso sai com o motivo do evento" 1 "$(says 'failed to reserve container name')"
verdict "pod preso não esconde o que ainda sobe" 1 "$(says monitoring/grafana-0)"

cluster_up
row pods "tasks-prod postgres-0" "Pending PodInitializing CreateContainerError False postgres <none> <none>"
post_reboot
verdict "init container preso sai com 1" 1 "$rc"

cluster_up
row workloads "Deployment kube-system coredns" "1 1 1 <none> <none> 0 2 2"
post_reboot
verdict "rollout travado com os pods antigos Ready sai com 2" 2 "$rc"
verdict "rollout travado com os pods antigos Ready aparece na lista" 1 "$(says 'kube-system/coredns: 0 de 1 pods na versão atual')"

cluster_up
row workloads "Deployment kube-system coredns" "1 1 1 <none> <none> 1 2 1"
post_reboot
verdict "mudança que o controlador ainda não processou sai com 2" 2 "$rc"

cluster_up
row pods "tasks-prod postgres-0" "Pending ImagePullBackOff <none> False postgres <none> <none>"
post_reboot
verdict "imagem que não baixa sai com 2" 2 "$rc"
verdict "imagem que não baixa manda ver os eventos" 1 "$(says 'esperar pode não resolver')"

for missing in nodes pods workloads; do
  cluster_up
  rm "$state/$missing"
  post_reboot
  verdict "API do cluster sem resposta para $missing sai com 2" 2 "$rc"
done

cluster_up
: >"$state/pods"
post_reboot
verdict "API do cluster sem nenhum pod listado sai com 2" 2 "$rc"

burn='ALERTS{alertname="TasksApiAvailabilityBudgetBurnFast", alertstate="firing", namespace="tasks-prod", severity="critical", slo="availability"} => 1 @[1767348000]'

slo_measured() {
  rm -rf "$state"
  mkdir -p "$state"
  echo 'up{job="monitoring/traefik", namespace="kube-system"} => 1 @[1767348000]' >"$state/up"
  echo 'tasks_api:requests:rate5m{namespace="tasks-prod"} => 0.2 @[1767348000]' >"$state/requests"
  echo >"$state/fast"
  echo >"$state/slow"
}

slo_gate() { run "$@" bash "$repo/scripts/slo-gate.sh" ctx; }

slo_measured
slo_gate
verdict "slo-gate sem alerta e com o Traefik coletado sai com 0" 0 "$rc"

slo_measured
echo >"$state/up"
slo_gate
verdict "slo-gate sem a coleta do Traefik sai com 1" 1 "$rc"
verdict "slo-gate sem a coleta do Traefik diz o motivo" 1 "$(says 'não está coletando o Traefik')"
slo_gate SLO_GATE_REASON="corrige o pool"
verdict "SLO_GATE_REASON não vale sem a coleta do Traefik" 1 "$rc"

slo_measured
echo >"$state/requests"
slo_gate
verdict "slo-gate sem a série do prod sai com 1" 1 "$rc"
verdict "slo-gate sem a série do prod diz o motivo" 1 "$(says 'tasks_api:requests:rate5m')"
slo_gate SLO_GATE_REASON="corrige o pool"
verdict "SLO_GATE_REASON não vale sem a série do prod" 1 "$rc"

slo_measured
echo "$burn" >"$state/fast"
slo_gate
verdict "queima rápida sai com 1" 1 "$rc"
verdict "queima rápida lista o alerta" 1 "$(says TasksApiAvailabilityBudgetBurnFast)"
slo_gate SLO_GATE_REASON="corrige o pool"
verdict "queima rápida com SLO_GATE_REASON sai com 0" 0 "$rc"
verdict "queima rápida com SLO_GATE_REASON mostra o motivo" 1 "$(says 'corrige o pool')"

slo_measured
echo "${burn//critical/warning}" >"$state/slow"
slo_gate
verdict "queima lenta sai com 0" 0 "$rc"
verdict "queima lenta aparece na saída" 1 "$(says 'severity="warning"')"

for missing in up requests fast slow; do
  slo_measured
  rm "$state/$missing"
  slo_gate SLO_GATE_REASON="corrige o pool"
  verdict "consulta ao Prometheus com erro em $missing sai com 1" 1 "$rc"
done

image="ghcr.io/example/homelab/postgres"
digest="sha256:$(printf 'a%.0s' {1..64})"

prod_admits() {
  rm -rf "$state"
  mkdir -p "$state"
  echo "          image: $image:18@$digest" >"$state/manifest"
  printf '%s' "$image@sha256:*" >"$state/globs"
  printf 'enforce' >"$state/mode"
  printf 'true' >"$state/label"
  printf '%s\n' 'pv-data Retain data-postgres-0 Bound' 'pv-backups Retain postgres-backups Bound' >"$state/volumes"
  : >"$state/attested"
}

preflight() { run bash "$repo/scripts/prod-preflight.sh" rev ctx; }

prod_admits
preflight
verdict "preflight com tudo certo sai com 0" 0 "$rc"

prod_admits
printf 'ghcr.io/example/outro/postgres@sha256:*' >"$state/globs"
preflight
verdict "preflight com o digest fora da política sai com 1" 1 "$rc"
verdict "preflight com o digest fora da política diz o motivo" 1 "$(says "pede $image@$digest")"

prod_admits
printf 'warn' >"$state/mode"
preflight
verdict "preflight com a política em mode warn sai com 1" 1 "$rc"
verdict "preflight com a política em mode warn diz o motivo" 1 "$(says 'está com mode: warn')"

prod_admits
: >"$state/label"
preflight
verdict "preflight com o namespace sem o label sai com 1" 1 "$rc"
verdict "preflight com o namespace sem o label diz o motivo" 1 "$(says 'sem o label policy.sigstore.dev/include=true')"

prod_admits
rm "$state/attested"
preflight
verdict "preflight com o atestado recusado sai com 1" 1 "$rc"
verdict "preflight com o atestado recusado diz o motivo" 1 "$(says "verify recusou $image@$digest")"

prod_admits
printf '%s\n' 'pv-data Delete data-postgres-0 Bound' 'pv-backups Retain postgres-backups Bound' >"$state/volumes"
preflight
verdict "preflight com um PV em Delete sai com 1" 1 "$rc"
verdict "preflight com um PV em Delete diz qual" 1 "$(says 'reclaimPolicy Delete: pv-data')"

good=$(printf 'a%.0s' {1..40})
bad=$(printf 'b%.0s' {1..40})

sync_done() {
  rm -rf "$state"
  mkdir -p "$state"
  : >"$state/patches"
  echo '{"status":{"operationState":{"phase":"Succeeded","startedAt":"2026-01-02T09:00:00Z","operation":{"sync":{"revision":"'"$good"'"}},"syncResult":{"revision":"'"$good"'"}}}}' >"$state/app"
}

sync_stuck() {
  sync_done
  echo '{"operation":{"sync":{"revision":"'"$bad"'"}},"status":{"operationState":{"phase":"Running","startedAt":"2026-01-02T09:00:00Z","message":"waiting for healthy state of apps/StatefulSet/postgres","operation":{"initiatedBy":{"username":"admin"},"sync":{"revision":"'"$bad"'"}}}}}' >"$state/app"
}

prod_sync() { run env POLL_S=1 DRY_RUN_LIMIT_S=2 SYNC_LIMIT_S=2 TERMINATE_LIMIT_S=2 bash "$repo/scripts/prod-sync.sh" "$@"; }
patches() { jq -rs '[.[] | .[-1] | if .path == "/operation" then (if .value.sync.dryRun then "dry-run" else "sync" end) else .value end] | join(" ")' "$state/patches"; }

sync_done
prod_sync "$good" ctx
verdict "prod-sync sem operação em curso sai com 0" 0 "$rc"
verdict "prod-sync faz o dry-run antes do sync" "dry-run sync" "$(patches)"
verdict "prod-sync mostra o que o prune remove" 1 "$(says '  ConfigMap/antigo')"

sync_done
prod_sync "$good" ctx --dry-run
verdict "prod-sync --dry-run para depois do dry-run" "0 dry-run" "$rc $(patches)"

sync_stuck
prod_sync "$good" ctx
verdict "prod-sync com operação em curso sai com 1 sem mudar nada" "1 " "$rc $(patches)"
verdict "prod-sync com operação em curso diz a revisão" 1 "$(says "rev=$bad")"
verdict "prod-sync não escreve CR no terminal" 0 "$(grep -c $'\r' "$out" || true)"
verdict "prod-sync com operação em curso diz o recurso" 1 "$(says 'apps/StatefulSet/postgres')"

sync_stuck
prod_sync "$good" ctx --terminate
verdict "prod-sync --terminate encerra a operação e sincroniza" "0 Terminating dry-run sync" "$rc $(patches)"

sync_done
: >"$state/lost"
prod_sync "$good" ctx
verdict "prod-sync com o pedido perdido sai com 1, mesmo com a última operação em Succeeded no mesmo SHA" "1 dry-run" "$rc $(patches)"

sync_done
prod_sync main ctx
verdict "prod-sync sem o SHA completo sai com 2" "2 " "$rc $(patches)"

if [ "$fails" -ne 0 ]; then
  echo "$fails verificação(ões) falharam" >&2
  exit 1
fi
echo "todas as verificações passaram"
