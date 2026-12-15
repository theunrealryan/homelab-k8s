#!/usr/bin/env bash
set -euo pipefail

revision="${1:?uso: prod-preflight.sh <revisão> [contexto]}"
ctx="${2:-k3d-homelab}"
root=$(cd "$(dirname "$0")/.." && pwd)

manifest=$(git -C "$root" show "$revision:k8s/base/postgres-statefulset.yaml")
wanted=$(grep -o 'postgres:[^ ]*@sha256:[0-9a-f]*' <<<"$manifest" | sort -u || true)
if [ -z "$wanted" ] || [ "$(wc -l <<<"$wanted")" -ne 1 ]; then
  echo "não achei um único digest do Postgres em $revision" >&2
  exit 1
fi

allowed=$(kubectl get clusterimagepolicy postgres-official --context "$ctx" -o jsonpath='{.spec.images[*].glob}')

if [ "${allowed##*@}" != "${wanted##*@}" ]; then
  echo "o cluster ainda admite ${allowed##*@} e $revision pede ${wanted##*@};" >&2
  echo "rode o terraform apply antes do sync, senão o postgres-0 do tasks-prod é recriado e barrado na admissão" >&2
  exit 1
fi
echo "política de admissão do Postgres confere com $revision: ${wanted##*@}"
