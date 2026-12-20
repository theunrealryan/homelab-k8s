#!/usr/bin/env bash
set -euo pipefail

revision="${1:?uso: prod-preflight.sh <revisão> [contexto] [pvcs-esperados]}"
ctx="${2:-k3d-homelab}"
expected_claims="${3:-}"
root=$(cd "$(dirname "$0")/.." && pwd)

manifests=""
for f in k8s/base/postgres-statefulset.yaml k8s/base/postgres-backup.yaml; do
  manifests+=$(git -C "$root" show "$revision:$f") || { echo "não consegui ler $f em $revision; a revisão foi buscada (git fetch)?" >&2; exit 1; }
  manifests+=$'\n'
done
wanted=$(grep -o 'ghcr.io/[^ ]*/postgres:[^ ]*@sha256:[0-9a-f]*' <<<"$manifests" | sort -u || true)
if [ -z "$wanted" ] || [ "$(wc -l <<<"$wanted")" -ne 1 ]; then
  echo "não achei uma única imagem do Postgres do GHCR no StatefulSet e no CronJob de backup em $revision" >&2
  exit 1
fi
repo="${wanted%%:*}"
digest="${wanted##*@}"

allowed=$(kubectl get clusterimagepolicy postgres-provenance --context "$ctx" -o jsonpath='{.spec.images[*].glob}') ||
  { echo "não consegui ler a ClusterImagePolicy postgres-provenance no contexto $ctx" >&2; exit 1; }

matched=""
if grep -qxF "$repo@sha256:*" <<<"${allowed// /$'\n'}"; then matched="$repo@sha256:*"; fi
if [ -z "$matched" ]; then
  echo "o cluster admite [${allowed}] e $revision pede $repo@$digest;" >&2
  echo "rode o terraform apply antes do sync, senão o postgres-0 do tasks-prod é recriado e barrado na admissão" >&2
  exit 1
fi
echo "política de admissão do Postgres admite a imagem de $revision ($matched): $repo@$digest"

volumes=$(kubectl get pv --context "$ctx" -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="tasks-prod")]}{.metadata.name}{" "}{.spec.persistentVolumeReclaimPolicy}{" "}{.spec.claimRef.name}{" "}{.status.phase}{"\n"}{end}') ||
  { echo "não consegui listar os PVs no contexto $ctx" >&2; exit 1; }
deleting=$(awk '$2 == "Delete" {print $1}' <<<"$volumes")
if [ -n "$deleting" ]; then
  echo "PVs do tasks-prod com reclaimPolicy Delete: $(tr '\n' ' ' <<<"$deleting")" >&2
  echo "apagar o PVC apagaria o volume com os dados; para cada um, rode kubectl patch pv <pv> --context $ctx -p '{\"spec\":{\"persistentVolumeReclaimPolicy\":\"Retain\"}}'" >&2
  exit 1
fi
echo "nenhum PV do tasks-prod com reclaimPolicy Delete ($(grep -c . <<<"$volumes" || true) PVs)"

if [ -n "$expected_claims" ]; then
  expected=$(tr ',' '\n' <<<"$expected_claims" | sort)
  found=$(awk 'NF {print $3}' <<<"$volumes" | sort)
  if [ "$found" != "$expected" ]; then
    echo "PVCs com PV no tasks-prod: [$(tr '\n' ' ' <<<"$found")]; esperado: [$(tr '\n' ' ' <<<"$expected")]" >&2
    exit 1
  fi
  notretain=$(awk '$2 != "Retain" {print $1}' <<<"$volumes")
  if [ -n "$notretain" ]; then
    echo "PVs do tasks-prod sem reclaimPolicy Retain: $(tr '\n' ' ' <<<"$notretain")" >&2
    exit 1
  fi
  unbound=$(awk '$4 != "Bound" {print $1}' <<<"$volumes")
  if [ -n "$unbound" ]; then
    echo "PVs do tasks-prod fora de Bound: $(tr '\n' ' ' <<<"$unbound")" >&2
    exit 1
  fi
  echo "PVs do tasks-prod: exatamente $expected_claims, todos Bound e com Retain"
fi
