#!/usr/bin/env bash
set -euo pipefail

ctx="${1:-k3d-homelab}"
query='ALERTS{alertstate="firing",namespace="tasks-prod",slo=~".+"}'

firing=$(kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context "$ctx" -- \
  promtool query instant http://localhost:9090 "$query")

if [ -n "$firing" ]; then
  echo "alerta de SLO disparado no tasks-prod; pela ADR 0013, só a correção ou a volta para a revisão anterior seguem:" >&2
  echo "$firing" >&2
  exit 1
fi
echo "nenhum alerta de SLO disparado no tasks-prod"
