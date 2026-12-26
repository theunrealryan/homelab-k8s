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
countdown() {
  local n
  [ -e "$STUB/$1" ] || return 1
  n=$(cat "$STUB/$1")
  [ "$n" -gt 0 ] || return 1
  echo "$((n - 1))" >"$STUB/$1"
}
edit() {
  jq --argjson p "${2:-null}" "$1" "$STUB/app" >"$STUB/app.new"
  mv "$STUB/app.new" "$STUB/app"
}
patch_app() {
  local kind
  kind=$(jq -rn --argjson p "$1" '$p[-1] | if .path != "/operation" then "terminate" elif .value.sync.dryRun then "dry-run" else "sync" end')
  if [ -d "$STUB/on-$kind" ]; then cp "$STUB/on-$kind/"* "$STUB/"; fi
  if [ -e "$STUB/race" ]; then edit "$(cat "$STUB/race")"; fi
  if ! jq -e --argjson p "$1" '. as $app | all($p[] | select(.op == "test"); . as $t | ($app | getpath($t.path[1:] | split("/"))) == $t.value)' "$STUB/app" >/dev/null; then
    echo "simulado: o test do patch falhou" >&2
    exit 1
  fi
  echo "$kind$(jq -rn --argjson p "$1" 'if $p[-1].value.sync.prune? then "+prune" else "" end')" >>"$STUB/patches"
  [ ! -e "$STUB/lost" ] || return 0
  edit '.operation = null | $p[-1].value as $v | if $p[-1].path == "/operation"
    then .status.operationState = {phase: "Succeeded", startedAt: "2026-01-02T10:00:00Z", message: "ok", operation: $v, syncResult: {revision: $v.sync.revision, resources: [{kind: "Service", name: "postgres", status: "Synced"}]}}
    else .status.operationState += {phase: "Failed", message: "Operation terminated"} end' "$1"
  if [ -e "$STUB/polls" ]; then edit '.status.operationState.phase = "Running"'; fi
  if [ -e "$STUB/killed" ]; then kill -TERM "$PPID"; fi
  if [ -e "$STUB/result" ]; then
    edit "$(cat "$STUB/result")"
    rm "$STUB/result"
  fi
}
if [[ " $* " != *" --context ctx "* ]]; then echo "simulado: chamada sem --context ctx: kubectl $*" >&2; exit 1; fi
case "$*" in
  "get nodes "*'READY:.status.conditions[?(@.type=="Ready")].status'*) reply nodes ;;
  "get pods "*'READY:.status.conditions[?(@.type=="Ready")].status'*) reply pods ;;
  "get deployments,statefulsets,daemonsets "*) reply workloads ;;
  "get --raw /api/v1/nodes/"*"/proxy/metrics/resource "*) node="${3#/api/v1/nodes/}"; reply "kubelet-${node%%/*}" ;;
  "get secret postgres-backup "*"{{len (index .data "*) reply password-size ;;
  "get events "*) echo 'Error: failed to reserve container name "postgres_postgres-0_tasks-prod": name is reserved' ;;
  *' up{job="monitoring/traefik"} == 1') reply up ;;
  *' tasks_api:requests:rate5m{namespace="tasks-prod"}') reply requests ;;
  *' tasks_api:requests_non_error:rate1h{namespace="tasks-prod"} * 3600 >= 50 or tasks_api:requests_non_error:rate6h{namespace="tasks-prod"} * 21600 >= 50') reply enough ;;
  *' ALERTS{alertstate="firing",namespace="tasks-prod",slo=~".+",severity="critical"}') reply fast ;;
  *' ALERTS{alertstate="firing",namespace="tasks-prod",slo=~".+",severity="warning"}') reply slow ;;
  *' ALERTS{alertname="TasksApiProbeFailing",alertstate="firing"}') reply probe ;;
  *' probe_success{job="monitoring/prod-probe"} == 1') reply probing ;;
  "get clusterimagepolicy postgres-provenance "*glob*) reply globs ;;
  "get clusterimagepolicy postgres-provenance "*mode*) reply mode ;;
  "get namespace tasks-prod "*"{.metadata.labels}") reply labels ;;
  "get namespace tasks-prod "*) reply label ;;
  "get pv "*'.items[?(@.spec.claimRef.namespace=="tasks-prod")]'*) reply volumes ;;
  "get pvc -n tasks-prod "*) reply claims ;;
  "get application tasks-prod "*)
    if countdown flaky; then echo "simulado: leitura recusada" >&2; exit 1; fi
    if [ -e "$STUB/polls" ] && ! countdown polls; then
      rm "$STUB/polls"
      edit '.status.operationState.phase = "Succeeded"'
    fi
    reply app
    ;;
  "patch application tasks-prod "*) patch_app "${!#}" ;;
  "get statefulset postgres "*) reply statefulset ;;
  "get pod postgres-0 "*) reply pod ;;
  "get pvc data-postgres-0 "*) reply pvc ;;
  *) echo "simulado: chamada desconhecida: kubectl $*" >&2; exit 1 ;;
esac
EOF

cat >"$work/bin/git" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "-C "*" show rev:k8s/base/postgres-statefulset.yaml") cat "$STUB/manifest" ;;
  "-C "*" show rev:k8s/base/postgres-backup.yaml") cat "$STUB/manifest-backup" ;;
  "-C "*" fetch --quiet origin +refs/heads/main:refs/remotes/origin/main") [ ! -e "$STUB/offline" ] ;;
  "-C "*" rev-list --first-parent refs/remotes/origin/main") cat "$STUB/merged" ;;
  *) echo "simulado: chamada desconhecida: git $*" >&2; exit 1 ;;
esac
EOF

cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "$(cat "$STUB/attested")" ] || { echo "simulado: atestado recusado: gh $*" >&2; exit 1; }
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

cluster_up
row workloads "Deployment tasks-prod tasks-api" "0 <none> <none> <none> <none> <none> 1 1"
post_reboot
verdict "API em zero réplicas depois do reboot sai com 2 e aparece na lista" "2 1" "$rc $(says 'tasks-prod/tasks-api: 0 réplicas pedidas')"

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

outage='ALERTS{alertname="TasksApiProbeFailing", alertstate="firing", namespace="tasks-prod", severity="critical"} => 1 @[1767348000]'
burn='ALERTS{alertname="TasksApiAvailabilityBudgetBurnFast", alertstate="firing", namespace="tasks-prod", severity="critical", slo="availability"} => 1 @[1767348000]'

slo_measured() {
  rm -rf "$state"
  mkdir -p "$state"
  echo 'up{job="monitoring/traefik", namespace="kube-system"} => 1 @[1767348000]' >"$state/up"
  echo 'tasks_api:requests:rate5m{namespace="tasks-prod"} => 0.2 @[1767348000]' >"$state/requests"
  echo '{namespace="tasks-prod"} => 72 @[1767348000]' >"$state/enough"
  echo >"$state/fast"
  echo >"$state/slow"
  echo >"$state/probe"
  echo 'probe_success{job="monitoring/prod-probe", namespace="monitoring"} => 1 @[1767348000]' >"$state/probing"
}

slo_gate() { run "$@" bash "$repo/scripts/slo-gate.sh" ctx; }

slo_measured
slo_gate
verdict "slo-gate sem alerta e com o Traefik coletado sai com 0" 0 "$rc"
verdict "slo-gate com tráfego para o alerta disparar não avisa" 0 "$(says 'menos de 50 requisições')"
verdict "slo-gate com a sonda em 200 não avisa da sonda" 0 "$(says 'sem resposta 200 da sonda')"

slo_measured
echo >"$state/enough"
slo_gate
verdict "slo-gate com pouco tráfego sai com 0" 0 "$rc"
verdict "slo-gate com pouco tráfego avisa que o alerta não dispara" 1 "$(says 'menos de 50 requisições')"
echo "${burn//critical/warning}" >"$state/slow"
slo_gate
verdict "queima lenta com pouco tráfego sai com 0" 0 "$rc"
verdict "queima lenta com pouco tráfego mantém o aviso" 1 "$(says 'menos de 50 requisições')"
verdict "queima lenta com pouco tráfego lista o alerta" 1 "$(says 'severity="warning"')"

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

slo_measured
echo "$outage" >"$state/probe"
echo >"$state/probing"
slo_gate
verdict "sonda do prod falhando sai com 1" 1 "$rc"
verdict "sonda do prod falhando lista o alerta" 1 "$(says 'alertname="TasksApiProbeFailing"')"
slo_gate SLO_GATE_REASON="devolve o Ingress"
verdict "sonda do prod falhando com SLO_GATE_REASON sai com 0" 0 "$rc"
verdict "sonda do prod falhando com SLO_GATE_REASON mostra o motivo" 1 "$(says 'devolve o Ingress')"
echo >"$state/requests"
slo_gate SLO_GATE_REASON="devolve o Ingress"
verdict "SLO_GATE_REASON vale com a sonda falhando e nenhuma visita medida" 0 "$rc"
echo >"$state/up"
slo_gate SLO_GATE_REASON="devolve o Ingress"
verdict "SLO_GATE_REASON não vale com a sonda falhando e sem a coleta do Traefik" 1 "$rc"

slo_measured
echo >"$state/probing"
slo_gate
verdict "slo-gate num cluster sem a sonda sai com 0" 0 "$rc"
verdict "slo-gate num cluster sem a sonda avisa" 1 "$(says 'sem resposta 200 da sonda')"

for missing in up requests enough fast slow probe probing; do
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
  echo "          image: $image:18@$digest" | tee "$state/manifest" >"$state/manifest-backup"
  printf '%s' "$image@sha256:*" >"$state/globs"
  printf 'enforce' >"$state/mode"
  printf 'true' >"$state/label"
  printf '{"policy.sigstore.dev/include":"true"}' >"$state/labels"
  printf '%s\n' 'pv-data Retain data-postgres-0 Bound' 'pv-backups Retain postgres-backups Bound' >"$state/volumes"
  printf '%s\n' 'data-postgres-0 ' 'postgres-backups ' >"$state/claims"
  echo "attestation verify oci://$image@$digest --repo example/homelab --signer-workflow example/homelab/.github/workflows/ci.yml --source-ref refs/heads/main --predicate-type https://slsa.dev/provenance/v1" >"$state/attested"
}

preflight() { run bash "$repo/scripts/prod-preflight.sh" rev ctx "$@"; }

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
printf '{"policy.sigstore.dev/include":"true","webhooks.knative.dev/exclude":""}' >"$state/labels"
preflight
verdict "preflight com o label que desliga o webhook recusa e diz o motivo" "1 1" "$rc $(says 'tem o label webhooks.knative.dev/exclude')"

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

prod_admits
preflight postgres-backups,data-postgres-0
verdict "preflight com os PVCs esperados sai com 0" 0 "$rc"

while IFS='|' read -r file edit reason; do
  prod_admits
  sed -i "$edit" "$state/$file"
  preflight postgres-backups,data-postgres-0
  verdict "preflight com $edit em $file recusa e diz o motivo" "1 1" "$rc $(says "$reason")"
done <<'EOF'
manifest-backup|s/:18@/:17@/|esperava uma única referência de imagem do Postgres
volumes|/data-postgres-0/d|PVCs com PV no tasks-prod: [postgres-backups ]
volumes|/data-postgres-0/s/Bound/Released/|fora de Bound: pv-data
claims|/data-postgres-0/s/$/2026-01-02T09:00:00Z/|marcados para remoção: data-postgres-0 (desde 2026-01-02T09:00:00Z)
mode|s/enforce/outro/|está com mode: outro
label|s/true/false/|sem o label policy.sigstore.dev/include=true
EOF

for missing in globs mode label labels volumes claims; do
  prod_admits
  rm "$state/$missing"
  preflight
  verdict "preflight sem resposta do cluster para $missing recusa" "1 1" "$rc $(says 'não consegui l')"
done

prod_admits
sed -i 's/@.*//' "$state/manifest" "$state/manifest-backup"
preflight
verdict "preflight com a imagem sem digest recusa e diz o motivo" "1 1" "$rc $(says 'não está fixada por digest')"

good=$(printf 'a%.0s' {1..40})
bad=$(printf 'b%.0s' {1..40})
began=2026-01-02T09:00:00Z
prunes='.status.operationState.syncResult.resources += [{kind: "ConfigMap", name: "antigo", status: "Pruned"}]'
others='.status.operationState = {phase: "Running", startedAt: "2026-01-02T10:00:00Z", message: "waiting", operation: {initiatedBy: {username: "outra-pessoa"}, sync: {revision: "'"$bad"'"}}}'

sync_done() {
  rm -rf "$state"
  mkdir -p "$state/on-dry-run" "$state/on-sync" "$state/on-terminate"
  : >"$state/patches"
  echo "$good" >"$state/merged"
  echo '{"status":{"operationState":{"phase":"Succeeded","startedAt":"'"$began"'","operation":{"sync":{"revision":"'"$good"'"}},"syncResult":{"revision":"'"$good"'"}}}}' >"$state/app"
}

sync_stuck() {
  sync_done
  echo '{"operation":{"sync":{"revision":"'"$bad"'"}},"status":{"operationState":{"phase":"Running","startedAt":"'"$began"'","message":"waiting for healthy state of apps/StatefulSet/postgres","operation":{"initiatedBy":{"username":"admin"},"sync":{"revision":"'"$bad"'"}}}}}' >"$state/app"
}

postgres_stuck() {
  sync_done
  echo 5 >"$state/on-sync/polls"
  echo '{"metadata":{"generation":3},"status":{"observedGeneration":3,"updateRevision":"boa"}}' >"$state/statefulset"
  echo '{"metadata":{"uid":"u1","labels":{"controller-revision-hash":"ruim"}},"status":{"conditions":[{"type":"Ready","status":"False"}]}}' >"$state/pod"
  echo '{"metadata":{"name":"data-postgres-0"}}' >"$state/pvc"
}

change() {
  jq "$2" "$state/$1" >"$state/new"
  mv "$state/new" "$state/$1"
}

prod_sync() { run env POLL_S="${poll_s:-0}" DRY_RUN_LIMIT_S=60 SYNC_LIMIT_S="${sync_limit_s:-60}" TERMINATE_LIMIT_S=60 bash "$repo/scripts/prod-sync.sh" "$@"; }
patches() { tr '\n' ' ' <"$state/patches"; }
delete_pod="kubectl delete pod postgres-0"
still_running="a operação pedida continua no Argo CD"

sync_done
prod_sync "$good" ctx
verdict "prod-sync faz o dry-run com prune e depois o sync" "0 dry-run+prune sync " "$rc $(patches)"
verdict "prod-sync que terminou não fala em operação pendente" 0 "$(says "$still_running")"

sync_done
prod_sync "$good" ctx --dry-run
verdict "prod-sync --dry-run para depois do dry-run" "0 dry-run+prune " "$rc $(patches)"

sync_done
echo "$prunes" >"$state/on-dry-run/result"
prod_sync "$good" ctx
verdict "prod-sync com algo a remover para antes do sync" "1 dry-run+prune " "$rc $(patches)"
verdict "prod-sync mostra o que o prune remove" 1 "$(says '  ConfigMap/antigo')"
sync_done
echo "$prunes" >"$state/on-dry-run/result"
prod_sync "$good" ctx --prune
verdict "prod-sync --prune segue para o sync com prune" "0 dry-run+prune sync+prune " "$rc $(patches)"

sync_stuck
prod_sync "$good" ctx
verdict "prod-sync com operação em curso sai com 1 sem mudar nada" "1 " "$rc $(patches)"
verdict "prod-sync com operação em curso diz a revisão" 1 "$(says "rev=$bad")"
verdict "prod-sync com operação em curso diz o recurso" 1 "$(says 'apps/StatefulSet/postgres')"
verdict "prod-sync com operação em curso mostra o valor do --terminate" 1 "$(says "--terminate=$began")"
verdict "prod-sync não escreve CR no terminal" 0 "$(tr -dc '\r' <"$out" | wc -c | tr -d ' ')"

sync_stuck
prod_sync "$good" ctx "--terminate=$began"
verdict "prod-sync --terminate encerra a operação e sincroniza" "0 terminate dry-run+prune sync " "$rc $(patches)"

sync_stuck
prod_sync "$good" ctx --terminate=2026-01-02T08:00:00Z
verdict "prod-sync --terminate de outra operação recusa sem mudar nada" "1 " "$rc $(patches)"

sync_done
prod_sync "$good" ctx "--terminate=$began"
verdict "prod-sync --terminate sem operação em curso recusa sem mudar nada" "1 " "$rc $(patches)"

for race in '.status.operationState.startedAt = "2026-01-02T10:00:00Z"' '.status.operationState.phase = "Succeeded"'; do
  sync_stuck
  echo "$race" >"$state/on-terminate/race"
  prod_sync "$good" ctx "--terminate=$began"
  verdict "prod-sync não encerra a operação que mudou antes do patch ($race)" "1 " "$rc $(patches)"
done

sync_done
change app '.operation = {sync: {revision: "x"}}'
prod_sync "$good" ctx
verdict "prod-sync com pedido ainda não iniciado sai com 1 sem mudar nada" "1 " "$rc $(patches)"

sync_done
prod_sync "$bad" ctx
verdict "prod-sync com commit fora da main sai com 1 sem mudar nada" "1 " "$rc $(patches)"
verdict "prod-sync com commit fora da main diz o motivo" 1 "$(says "não achei $bad entre os merges")"

sync_done
: >"$state/merged"
prod_sync "$good" ctx --unmerged
verdict "prod-sync --unmerged avisa e sincroniza" "0 1 dry-run+prune sync " "$rc $(says 'aviso: --unmerged') $(patches)"

sync_done
rm "$state/merged"
prod_sync "$good" ctx
verdict "prod-sync num clone sem a origin/main recusa sem mudar nada" "1 " "$rc $(patches)"

sync_done
touch "$state/offline"
prod_sync "$good" ctx
verdict "prod-sync sem git fetch avisa e confere com a origin/main local" "0 1" "$rc $(says 'o git fetch falhou')"
prod_sync "$bad" ctx
verdict "prod-sync sem git fetch ainda recusa commit fora da main" 1 "$rc"

for args in "main" "$good ctx --terminate" "$good ctx --dry-run --terminate=$began" "$good ctx sobra"; do
  sync_stuck
  read -ra words <<<"$args"
  prod_sync "${words[@]}"
  verdict "prod-sync ${args//$good/<sha>} sai com 2 sem mudar nada" "2 " "$rc $(patches)"
done

for kind in dry-run sync; do
  for result in '.status.operationState.phase = "Failed"' '.status.operationState.syncResult.revision = "'"$bad"'"'; do
    sync_done
    echo "$result" >"$state/on-$kind/result"
    prod_sync "$good" ctx
    verdict "prod-sync com $result no $kind sai com 1" 1 "$rc"
    verdict "prod-sync com $result no $kind para ali" "$kind" "$(tail -n 1 "$state/patches" | sed 's/+prune//')"
  done
done

sync_done
echo "$others" >"$state/on-sync/result"
prod_sync "$good" ctx
verdict "prod-sync com a operação de outra pessoa na frente sai com 1" 1 "$rc"
verdict "prod-sync com a operação de outra pessoa na frente diz de quem é" 1 "$(says outra-pessoa)"
verdict "prod-sync com a operação de outra pessoa na frente não espera o limite" 0 "$(says 'sem resultado')"

sync_done
echo 3 >"$state/on-sync/flaky"
echo 2 >"$state/on-sync/polls"
prod_sync "$good" ctx
verdict "prod-sync tolera leituras que falham durante o sync" 0 "$rc"

sync_stuck
echo 3 >"$state/on-terminate/flaky"
prod_sync "$good" ctx "--terminate=$began"
verdict "prod-sync tolera leituras que falham no encerramento" 0 "$rc"

for broken in lost flaky; do
  sync_done
  echo 999 >"$state/on-sync/$broken"
  poll_s=1 sync_limit_s=2 prod_sync "$good" ctx
  verdict "prod-sync sem resposta ($broken) sai com 1 no limite" "1 1" "$rc $(says 'sem resultado em 2 s')"
  verdict "prod-sync sem resposta ($broken) diz que a operação continua" 1 "$(says "$still_running")"
done

sync_done
touch "$state/on-sync/killed"
prod_sync "$good" ctx
verdict "prod-sync interrompido durante o pedido diz que ele pode ter chegado" "1 1 0" "$([ "$rc" -ne 0 ] && echo 1 || echo 0) $(says 'pode ter recebido a operação') $(says "$still_running")"

postgres_stuck
prod_sync "$good" ctx
verdict "postgres-0 preso na revisão que falhou: prod-sync manda apagar, uma vez" "0 1" "$rc $(says "$delete_pod")"

postgres_stuck
change pvc '.metadata.deletionTimestamp = "2026-01-02T09:00:00Z"'
prod_sync "$good" ctx
verdict "PVC marcado para remoção: prod-sync não manda apagar o pod" 0 "$(says "$delete_pod")"
verdict "PVC marcado para remoção: prod-sync diz para não apagar" 1 "$(says 'não apague o postgres-0')"

postgres_stuck
rm "$state/pvc"
prod_sync "$good" ctx
verdict "PVC sem leitura: prod-sync não manda apagar o pod" 0 "$(says "$delete_pod")"

while IFS='|' read -r file filter; do
  postgres_stuck
  change "$file" "$filter"
  prod_sync "$good" ctx
  verdict "prod-sync não manda apagar o pod com $filter" "0 0" "$rc $(says "$delete_pod")"
done <<'EOF'
statefulset|.status.observedGeneration = 2
pod|.metadata.labels["controller-revision-hash"] = "boa"
pod|.metadata.deletionTimestamp = "2026-01-02T09:00:00Z"
pod|.status.conditions[0].status = "True"
EOF

postgres_stuck
echo 1 >"$state/on-sync/polls"
prod_sync "$good" ctx
verdict "prod-sync não manda apagar o pod que só passou por esse estado" "0 0" "$rc $(says "$delete_pod")"

rm -rf "$state"
mkdir -p "$state"
echo 0 >"$state/password-size"
run bash "$repo/scripts/backup-role.sh" tasks-prod ctx
verdict "backup-role recusa senha vazia" "1 1" "$rc $(says 'postgres-backup em tasks-prod está vazia')"

if [ "$fails" -ne 0 ]; then
  echo "$fails verificação(ões) falharam" >&2
  exit 1
fi
echo "todas as verificações passaram"
