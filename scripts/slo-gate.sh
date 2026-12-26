#!/usr/bin/env bash
set -euo pipefail

ctx="${1:-k3d-homelab}"

query() {
  kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context "$ctx" -- \
    promtool query instant http://localhost:9090 "$1"
}

firing() { query "ALERTS{alertstate=\"firing\",namespace=\"tasks-prod\",slo=~\".+\",severity=\"$1\"}"; }

no_data() {
  echo "$1; sem esse dado nenhum alerta de SLO dispara, e a promoção espera. SLO_GATE_REASON não vale aqui: ele libera a correção de uma queima vista, e sem dado não dá para ver se há queima" >&2
  exit 1
}

if ! scraped=$(query 'up{job="monitoring/traefik"} == 1') || ! measured=$(query 'tasks_api:requests:rate5m{namespace="tasks-prod"}') ||
  ! enough=$(query 'tasks_api:requests_non_error:rate1h{namespace="tasks-prod"} * 3600 >= 50 or tasks_api:requests_non_error:rate6h{namespace="tasks-prod"} * 21600 >= 50') ||
  ! fast=$(firing critical) || ! slow=$(firing warning) ||
  ! probe=$(query 'ALERTS{alertname="TasksApiProbeFailing",alertstate="firing"}') || ! probing=$(query 'probe_success{job="monitoring/prod-probe"} == 1'); then
  echo "a consulta ao Prometheus falhou; a promoção espera o gate responder" >&2
  exit 1
fi

if [ -z "$scraped" ]; then
  no_data "o Prometheus não está coletando o Traefik (job monitoring/traefik), a fonte dos SLOs (runbook TraefikMetricsDown em docs/runbooks/tasks-api.md)"
fi

if [ -n "$probe" ]; then
  if [ -z "${SLO_GATE_REASON:-}" ]; then
    echo "a sonda do prod está falhando ou parou (runbook TasksApiProbeFailing em docs/runbooks/tasks-api.md); só a promoção da correção segue, com SLO_GATE_REASON registrando qual; a volta para a revisão anterior é pelo sync do Argo CD:" >&2
    printf '%s\n' "$probe" ${fast:+"$fast"} >&2
    exit 1
  fi
  echo "a sonda do prod está falhando ou parou; seguindo por SLO_GATE_REASON (${SLO_GATE_REASON}), que precisa constar no PR:" >&2
  printf '%s\n' "$probe" ${fast:+"$fast"} ${slow:+"$slow"} >&2
  exit 0
fi

if [ -z "$measured" ]; then
  no_data "o Traefik é coletado, mas não há tasks_api:requests:rate5m do tasks-prod: ou o prod não recebeu visita desde que o Traefik subiu ou o Ingress voltou (a sonda não conta; faça um GET, espere 1 min e rode de novo), ou a série mudou de nome"
fi

if [ -n "$fast" ]; then
  if [ -n "${SLO_GATE_REASON:-}" ]; then
    echo "queima rápida de orçamento no tasks-prod; seguindo pela exceção da ADR 0013 (${SLO_GATE_REASON}), que precisa constar no PR:" >&2
    echo "$fast" >&2
    if [ -n "$slow" ]; then echo "$slow" >&2; fi
    exit 0
  fi
  echo "queima rápida de orçamento no tasks-prod; pela ADR 0013, só a promoção da correção segue, com SLO_GATE_REASON registrando qual; a volta para a revisão anterior é pelo sync do Argo CD:" >&2
  echo "$fast" >&2
  exit 1
fi

if [ -z "$enough" ]; then
  echo "aviso: o tasks-prod teve menos de 50 requisições sem erro na última hora e nas últimas 6 h; abaixo desse mínimo a queima rápida pode não disparar, e a falta dela não diz nada sobre a versão no ar" >&2
fi

if [ -z "$probing" ]; then
  echo "aviso: sem resposta 200 da sonda do prod na última coleta: ou este cluster não tem a sonda, ou ela falhou há pouco; assim, uma queda sem visitas não aparece aqui" >&2
fi

if [ -n "$slow" ]; then
  echo "queima lenta de orçamento no tasks-prod; pela ADR 0013, a promoção segue se a causa for conhecida, estiver registrada no PR e não estiver no que vai ser promovido:" >&2
  echo "$slow" >&2
  exit 0
fi

echo "nenhum alerta de SLO nem da sonda disparado no tasks-prod, com o Traefik sendo coletado"
