#!/usr/bin/env bash
set -euo pipefail

ctx="${1:-k3d-homelab}"

firing() {
  kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context "$ctx" -- \
    promtool query instant http://localhost:9090 \
    "ALERTS{alertstate=\"firing\",namespace=\"tasks-prod\",slo=~\".+\",severity=\"$1\"}"
}

if ! fast=$(firing critical) || ! slow=$(firing warning); then
  echo "a consulta ao Prometheus falhou; a promoção espera o gate responder" >&2
  exit 1
fi

if [ -n "$fast" ]; then
  echo "queima rápida de orçamento no tasks-prod; pela ADR 0013, só a correção ou a volta para a revisão anterior seguem:" >&2
  echo "$fast" >&2
  exit 1
fi

if [ -n "$slow" ]; then
  echo "queima lenta de orçamento no tasks-prod; pela ADR 0013, a promoção segue se a causa for conhecida, estiver registrada no PR e não estiver no que vai ser promovido:" >&2
  echo "$slow" >&2
  exit 0
fi

echo "nenhum alerta de SLO disparado no tasks-prod"
