#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio apaga o Ingress do tasks-prod e só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
host=tasks.localhost
fire_limit="${PROBE_FIRE_LIMIT_S:-240}"
clear_limit="${PROBE_CLEAR_LIMIT_S:-300}"
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
gone=

cleanup() {
  if [ -n "$gone" ]; then
    echo "== o ensaio parou no meio: Ingress de volta pelo prod-sync.sh"
    bash "$repo/scripts/prod-sync.sh" "$good" "$ctx" --unmerged || echo "FALHOU: o Ingress do prod não voltou" >&2
  fi
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "FALHOU: $*" >&2
  echo "alertas no Prometheus:" >&2
  query 'ALERTS{alertname!~"Watchdog|InfoInhibitor"}' >&2 || true
  exit 1
}
query() {
  kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context "$ctx" -- \
    promtool query instant http://localhost:9090 "$1"
}
has() { local out; out=$(query "$1") && [ -n "$out" ]; }
counter() { local out; out=$(query "sum($1)") && out=$(sed -n 's/^.* => \([0-9]*\) @.*/\1/p' <<<"$out") && echo "${out:-0}"; }
lacks() { local out; out=$(query "$1") && [ -z "$out" ]; }
call() { curl -sS --max-time 5 --cacert "$work/ca.crt" --resolve "$host:8443:127.0.0.1" "$@"; }
code() { call -o /dev/null -w '%{http_code}' "$@" "https://$host:8443/ready" 2>/dev/null || true; }
serves() { [ "$(code)" = 200 ]; }
refuses() { ! serves; }

wait_for() {
  local limit="$1" what="$2" start=$SECONDS
  shift 2
  until "$@"; do
    [ $((SECONDS - start)) -lt "$limit" ] || return 1
    sleep 3
  done
  echo "ok: $what em $((SECONDS - start)) s"
}

firing='ALERTS{alertname="TasksApiProbeFailing",alertstate="firing"}'
slo='ALERTS{namespace="tasks-prod",slo=~".+"}'
router='traefik_router_requests_total{service="tasks-prod-tasks-api-http@kubernetes"}'
unrouted='traefik_entrypoint_requests_total{entrypoint="websecure",method="GET",code="404"}'
visits=200

kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"
good=$(kubectl get application tasks-prod -n argocd --context "$ctx" -o jsonpath='{range .status.history[*]}{.revision}{"\n"}{end}' | tail -n 1)

echo "== prod no ar, com o mínimo de 50 requisições que os alertas de SLO pedem"
serves || fail "o /ready do prod não responde 200 antes do ensaio"
call -f -o /dev/null --rate 100/s "https://$host:8443/ready?[1-1200]"
wait_for "$clear_limit" "tasks-prod com 50 requisições ou mais na janela de 1 h" has 'tasks_api:requests:rate1h{namespace="tasks-prod"} * 3600 >= 50' || fail "o Prometheus não mediu as requisições"
wait_for "$clear_limit" "nenhum alerta da sonda nem de SLO" lacks "$firing or $slo" || fail "já havia alerta antes do ensaio"
wait_for "$clear_limit" "a sonda chega ao router do prod como HEAD, o método que as regras de SLO excluem" has "${router%\}},method=\"HEAD\"}" || fail "nenhuma requisição HEAD no router do prod"

echo "== Ingress do prod apagado"
gone=1
kubectl delete ingress tasks-api -n tasks-prod --context "$ctx"
down=$SECONDS
wait_for 30 "cliente sem resposta 200" refuses || fail "o prod ainda responde sem o Ingress"
echo "resposta ao cliente: $(code) com a CA verificada, $(code -k) sem verificar"
wait_for "$fire_limit" "TasksApiProbeFailing disparado" has "$firing" || fail "nenhum alerta avisou da queda em $((SECONDS - down)) s"
echo "ok: alerta da sonda $((SECONDS - down)) s depois da queda"

echo "== $visits visitas sem o Ingress"
router_before=$(counter "$router")
unrouted_before=$(counter "$unrouted")
answers=$(call -k -o /dev/null -w '%{http_code}\n' --rate 100/s "https://$host:8443/ready?[1-$visits]" | sort | uniq -c | xargs)
[ "$answers" = "$visits 404" ] || fail "as visitas deviam receber 404: $answers"
wait_for 90 "$visits visitas contadas como 404 no entrypoint do Traefik" has "sum($unrouted) >= $((unrouted_before + visits))" || fail "o Prometheus não viu as visitas"
sleep 35
lacks "sum($router) > $router_before" || fail "o router do prod contou as visitas: eram $router_before, agora são $(counter "$router")"
lacks "$slo" || fail "um alerta de SLO reagiu à queda"
echo "ok: o contador do router do prod não subiu com as visitas ($router_before antes, $(counter "$router") depois), e nenhum alerta de SLO disparado ou pendente"

echo "== Ingress de volta pelo prod-sync.sh"
bash "$repo/scripts/prod-sync.sh" "$good" "$ctx" --unmerged
gone=
wait_for 60 "/ready do prod em 200" serves || fail "o prod não voltou"
wait_for "$clear_limit" "TasksApiProbeFailing resolvido" lacks "$firing" || fail "o alerta não resolveu"
lacks "$slo" || fail "um alerta de SLO ficou depois da volta"
echo "ok: sem alerta de SLO depois da volta"
echo "alerta da sonda ensaiado em $SECONDS s"
