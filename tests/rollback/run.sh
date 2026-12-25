#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio quebra o Postgres do tasks-prod e só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
host=tasks.localhost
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
good=$(app '{.status.operationState.syncResult.revision}')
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

echo "== kubectl patch com o SHA anterior"
request merge '{"operation":{"initiatedBy":{"username":"admin"},"sync":{"revision":"'"$good"'","source":null,"prune":true,"syncOptions":["ServerSideApply=true"]}}}'
wait_for 120 "StatefulSet de volta ao template anterior" template_is_good || { state; fail "o pedido de volta não foi atendido em 120 s"; }
wait_for 120 "/ready do prod em 200" prod_is_back || { state; fail "o prod não voltou"; }
after=$(count_tasks)
[ "$after" = "$before" ] || fail "tarefas antes: $before; depois: $after"
echo "ok: $after tarefas, as mesmas de antes"
