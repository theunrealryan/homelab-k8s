#!/usr/bin/env bash
set -euo pipefail

revision="${1:?uso: prod-preflight.sh <revisão> [contexto]}"
ctx="${2:-k3d-homelab}"
root=$(cd "$(dirname "$0")/.." && pwd)

manifests=""
for f in k8s/base/postgres-statefulset.yaml k8s/base/postgres-backup.yaml; do
  manifests+=$(git -C "$root" show "$revision:$f") || { echo "não consegui ler $f em $revision; a revisão foi buscada (git fetch)?" >&2; exit 1; }
  manifests+=$'\n'
done
wanted=$(grep -o 'postgres:[^ ]*@sha256:[0-9a-f]*' <<<"$manifests" | sed 's/.*@//' | sort -u || true)
if [ -z "$wanted" ] || [ "$(wc -l <<<"$wanted")" -ne 1 ]; then
  echo "não achei um único digest do Postgres no StatefulSet e no CronJob de backup em $revision" >&2
  exit 1
fi

allowed=$(kubectl get clusterimagepolicy postgres-official --context "$ctx" -o jsonpath='{.spec.images[*].glob}') ||
  { echo "não consegui ler a ClusterImagePolicy postgres-official no contexto $ctx" >&2; exit 1; }

digests=$(tr ' ' '\n' <<<"$allowed" | sed 's/.*@//')
if ! grep -qxF "$wanted" <<<"$digests"; then
  echo "o cluster admite [${allowed}] e $revision pede $wanted;" >&2
  echo "rode o terraform apply antes do sync, senão o postgres-0 do tasks-prod é recriado e barrado na admissão" >&2
  exit 1
fi
echo "política de admissão do Postgres aceita o digest de $revision: $wanted"

volumes=$(kubectl get pv --context "$ctx" -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="tasks-prod")]}{.metadata.name}{" "}{.spec.persistentVolumeReclaimPolicy}{"\n"}{end}') ||
  { echo "não consegui listar os PVs no contexto $ctx" >&2; exit 1; }
deleting=$(awk '$2 == "Delete" {print $1}' <<<"$volumes")
if [ -n "$deleting" ]; then
  echo "PVs do tasks-prod com reclaimPolicy Delete: $(tr '\n' ' ' <<<"$deleting")" >&2
  echo "apagar o PVC apagaria o volume com os dados; para cada um, rode kubectl patch pv <pv> --context $ctx -p '{\"spec\":{\"persistentVolumeReclaimPolicy\":\"Retain\"}}'" >&2
  exit 1
fi
echo "nenhum PV do tasks-prod com reclaimPolicy Delete ($(grep -c . <<<"$volumes" || true) PVs)"
