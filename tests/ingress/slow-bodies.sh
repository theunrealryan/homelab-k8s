#!/usr/bin/env bash
set -euo pipefail

usage="uso: slow-bodies.sh <namespace> <url-base> <host> [contexto]"
ns="${1:?$usage}"
base="${2:?$usage}"
host="${3:?$usage}"
ctx="${4:-k3d-homelab}"
per_replica="${PER_REPLICA:-8}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
addr="${base#*://}"
addr="${addr%%/*}"

replicas=$(kubectl get deployment tasks-api -n "$ns" --context "$ctx" -o jsonpath='{.status.readyReplicas}')
[[ "$replicas" =~ ^[1-9][0-9]*$ ]] || { echo "nenhuma réplica pronta da API em $ns" >&2; exit 1; }
echo "$replicas réplica(s) pronta(s), $per_replica conexões presas por réplica"

python3 -I "$here/slow_bodies.py" "${addr%:*}" "${addr##*:}" "$host" "$((replicas * per_replica))"
