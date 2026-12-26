#!/usr/bin/env bash
set -euo pipefail

ctx="${1:-k3d-homelab}"

node_of() {
  local pv node
  pv=$(kubectl get pvc "$1" -n tasks-prod --context "$ctx" -o jsonpath='{.spec.volumeName}')
  node=$(kubectl get pv "$pv" --context "$ctx" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')
  [ -n "$node" ] || { echo "o PV $pv, do PVC $1, não diz em que nó está" >&2; return 1; }
  echo "$node"
}

data=$(node_of data-postgres-0)
dumps=$(node_of postgres-backups)
echo "tasks-prod: banco em $data, dumps em $dumps"
if [ "$data" = "$dumps" ]; then
  echo "FALHOU: o banco e os dumps do prod estão no mesmo nó; a perda dele leva os dois" >&2
  exit 1
fi
