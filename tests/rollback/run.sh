#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio quebra o Postgres do tasks-prod e só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
host=tasks.localhost
ignored_for="${IGNORED_FOR_S:-45}"
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FALHOU: $*" >&2
  exit 1
}
app() { kubectl get application tasks-prod -n argocd --context "$ctx" -o jsonpath="$1"; }
sts() { kubectl get statefulset postgres -n tasks-prod --context "$ctx" -o jsonpath="$1"; }
pod() { kubectl get pod postgres-0 -n tasks-prod --context "$ctx" -o jsonpath="$1" 2>/dev/null || true; }
request() { kubectl patch application tasks-prod -n argocd --context "$ctx" --type "$1" -p "$2"; }
count_tasks() { kubectl exec -n tasks-prod postgres-0 -c postgres --context "$ctx" -- psql -X -U postgres -d tasks -tAqc "select count(*) from tasks"; }
call() { curl -sS --max-time 5 --cacert "$work/ca.crt" --resolve "$host:8443:127.0.0.1" "$@"; }
ready_code() { call -o /dev/null -w '%{http_code}' "https://$host:8443/ready" || true; }

wait_for() {
  local limit="$1" what="$2" start=$SECONDS
  shift 2
  until "$@"; do
    [ $((SECONDS - start)) -lt "$limit" ] || return 1
    sleep 2
  done
  echo "ok: $what em $((SECONDS - start)) s"
}

broken_and_held() {
  [ "$(pod '{.status.containerStatuses[0].state.waiting.reason}')" = CrashLoopBackOff ] &&
    [[ "$(app '{.status.operationState.phase} {.status.operationState.message}')" == Running*StatefulSet/postgres* ]]
}
template_is_good() { [ -z "$(sts '{.spec.template.spec.containers[0].args}')" ]; }
prod_is_back() { [ "$(ready_code)" = 200 ]; }

state() {
  app 'operationState: {.status.operationState.phase}, início {.status.operationState.startedAt}, {.status.operationState.message}{"\n"}pedido em .operation: {.operation.initiatedBy.username}{"\n"}'
  sts 'StatefulSet: args {.spec.template.spec.containers[0].args}, currentRevision {.status.currentRevision}, updateRevision {.status.updateRevision}{"\n"}'
  pod 'postgres-0: {.metadata.labels.controller-revision-hash}, {.status.containerStatuses[0].state}{"\n"}'
}

kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"
history=$(app '{range .status.history[*]}{.deployedAt} {.revision}{"\n"}{end}')
good=$(tail -n 1 <<<"$history" | cut -d' ' -f2)
repo_url=$(app '{.spec.source.repoURL}')
for n in 1 2 3; do
  call -f -o /dev/null -X POST -H 'Content-Type: application/json' -d "{\"title\":\"rollback $n\"}" "https://$host:8443/tasks"
done
before=$(count_tasks)
echo "== prod em $good com $before tarefas"

echo "== sync que quebra o Postgres do prod"
request json '[{"op":"add","path":"/operation","value":{"initiatedBy":{"username":"quebra"},"sync":{"revision":"'"$good"'","prune":true,"syncOptions":["ServerSideApply=true"],"source":{"repoURL":"'"$repo_url"'","path":"k8s/overlays/prod","targetRevision":"'"$good"'","kustomize":{"patches":[{"target":{"kind":"StatefulSet","name":"postgres"},"patch":"[{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/args\",\"value\":[\"postgres\",\"-c\",\"shared_buffers=quebrado\"]}]"}]}}}}}]'
wait_for 180 "postgres-0 em CrashLoopBackOff e a operação presa nele" broken_and_held || { state; fail "o sync não quebrou o Postgres"; }
state
echo "/ready: $(ready_code)"
[ "$(app '{range .status.history[*]}{.deployedAt} {.revision}{"\n"}{end}')" = "$history" ] || fail "o sync preso entrou em .status.history"
echo "ok: o sync preso não entrou em .status.history, e a última entrada é $good"

echo "== só o kubectl patch com o SHA anterior"
held=$(app '{.status.operationState.startedAt}')
request merge '{"operation":{"initiatedBy":{"username":"patch"},"sync":{"revision":"'"$good"'","source":null,"prune":true,"syncOptions":["ServerSideApply=true"]}}}'
if wait_for "$ignored_for" "StatefulSet de volta ao template anterior" template_is_good; then
  fail "o patch voltou a versão com um sync em curso; o prod-sync.sh e os docs partem do contrário"
fi
state
[ "$(app '{.status.operationState.startedAt}')" = "$held" ] || fail "a operação em curso não é mais a que quebrou o Postgres"
echo "ok: $ignored_for s depois do patch, a operação em curso ainda é a que quebrou o Postgres"

echo "== prod-sync.sh sem --terminate"
rc=0
bash "$repo/scripts/prod-sync.sh" "$good" "$ctx" --unmerged >"$work/refused" 2>&1 || rc=$?
cat "$work/refused"
terminate=$(grep -o -- '--terminate=.*' "$work/refused" || true)
if [ "$rc" -ne 1 ] || [ "$terminate" != "--terminate=$held" ] || ! grep -q 'StatefulSet/postgres' "$work/refused"; then
  fail "esperada a recusa com o recurso que segura a operação e o início dela, veio $rc"
fi

echo "== prod-sync.sh $terminate"
back=$SECONDS
bash "$repo/scripts/prod-sync.sh" "$good" "$ctx" --unmerged "$terminate" >"$work/sync" 2>&1 &
sync=$!
if ! wait_for 120 "pedido para apagar o postgres-0" grep -q 'kubectl delete pod postgres-0' "$work/sync"; then
  cat "$work/sync"
  state
  fail "o script não pediu para apagar o postgres-0"
fi
template_is_good || fail "o template do StatefulSet não voltou"
state
kubectl delete pod postgres-0 -n tasks-prod --context "$ctx"
rc=0
wait "$sync" || rc=$?
cat "$work/sync"
[ "$rc" -eq 0 ] || { state; fail "prod-sync.sh saiu com $rc"; }
wait_for 60 "/ready do prod em 200" prod_is_back || { state; fail "o prod não voltou"; }
echo "ok: do --terminate ao /ready em 200, $((SECONDS - back)) s"
after=$(count_tasks)
[ "$after" = "$before" ] || fail "tarefas antes: $before; depois: $after"
echo "ok: $after tarefas, as mesmas de antes"
kubectl exec -n tasks-prod postgres-0 -c postgres --context "$ctx" -- psql -X -U postgres -d tasks -tAqc "delete from tasks where title like 'rollback %'"
echo "volta com um sync preso ensaiada em $SECONDS s"
