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
refs=$(grep -hE '^[[:space:]]*(-[[:space:]]*)?image:' <<<"$manifests" |
  sed -E 's/^.*image:[[:space:]]*//; s/[[:space:]]*#.*$//; s/["'"'"']//g' |
  awk -F/ '$NF ~ /^postgres([:@]|$)/' | sort -u || true)
if [ -z "$refs" ] || [ "$(wc -l <<<"$refs")" -ne 1 ]; then
  echo "esperava uma única referência de imagem do Postgres no StatefulSet e no CronJob de backup em $revision; achei: [$(tr '\n' ' ' <<<"$refs")]" >&2
  exit 1
fi
if ! grep -qE '^[^@]+/postgres(:[^@/]+)?@sha256:[0-9a-f]{64}$|^postgres(:[^@/]+)?@sha256:[0-9a-f]{64}$' <<<"$refs"; then
  echo "a imagem do Postgres de $revision não está fixada por digest: $refs" >&2
  exit 1
fi
repo="${refs%%@*}"
repo="${repo%:*}"
digest="${refs##*@}"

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

mode=$(kubectl get clusterimagepolicy postgres-provenance --context "$ctx" -o jsonpath='{.spec.mode}') ||
  { echo "não consegui ler o mode da ClusterImagePolicy postgres-provenance no contexto $ctx" >&2; exit 1; }
if [ -n "$mode" ] && [ "$mode" != "enforce" ]; then
  echo "a ClusterImagePolicy postgres-provenance está com mode: $mode; só enforce recusa imagem sem atestado" >&2
  exit 1
fi
echo "postgres-provenance com mode: ${mode:-enforce (padrão da CRD)}"

include=$(kubectl get namespace tasks-prod --context "$ctx" -o jsonpath='{.metadata.labels.policy\.sigstore\.dev/include}') ||
  { echo "não consegui ler o namespace tasks-prod no contexto $ctx" >&2; exit 1; }
if [ "$include" != "true" ]; then
  echo "o namespace tasks-prod está sem o label policy.sigstore.dev/include=true; o policy-controller não valida as imagens dele" >&2
  exit 1
fi
labels=$(kubectl get namespace tasks-prod --context "$ctx" -o jsonpath='{.metadata.labels}') ||
  { echo "não consegui ler os labels do namespace tasks-prod no contexto $ctx" >&2; exit 1; }
if grep -qF '"webhooks.knative.dev/exclude"' <<<"$labels"; then
  echo "o namespace tasks-prod tem o label webhooks.knative.dev/exclude, e com ele o policy-controller não valida as imagens, mesmo com o include" >&2
  exit 1
fi
echo "namespace tasks-prod com policy.sigstore.dev/include=true e sem webhooks.knative.dev/exclude"

if [[ ! "$repo" =~ ^ghcr\.io/([^/]+/[^/]+)/postgres$ ]]; then
  echo "a imagem $repo não é do GHCR deste repositório, então não tem atestado do CI para conferir" >&2
  exit 1
fi
slug="${BASH_REMATCH[1]}"
if ! gh attestation verify "oci://$repo@$digest" --repo "$slug" \
  --signer-workflow "$slug/.github/workflows/ci.yml" --source-ref refs/heads/main \
  --predicate-type https://slsa.dev/provenance/v1 >/dev/null; then
  echo "o gh attestation verify recusou $repo@$digest: sem atestado de proveniência de $slug (ci.yml em refs/heads/main); o policy-controller também o recusaria" >&2
  exit 1
fi
echo "atestado de proveniência verificado para $repo@$digest ($slug, ci.yml, refs/heads/main)"

volumes=$(kubectl get pv --context "$ctx" -o jsonpath='{range .items[?(@.spec.claimRef.namespace=="tasks-prod")]}{.metadata.name}{" "}{.spec.persistentVolumeReclaimPolicy}{" "}{.spec.claimRef.name}{" "}{.status.phase}{"\n"}{end}') ||
  { echo "não consegui listar os PVs no contexto $ctx" >&2; exit 1; }
deleting=$(awk '$2 == "Delete" {print $1}' <<<"$volumes")
if [ -n "$deleting" ]; then
  echo "PVs do tasks-prod com reclaimPolicy Delete: $(tr '\n' ' ' <<<"$deleting")" >&2
  echo "apagar o PVC apagaria o volume com os dados; para cada um, rode kubectl patch pv <pv> --context $ctx -p '{\"spec\":{\"persistentVolumeReclaimPolicy\":\"Retain\"}}'" >&2
  exit 1
fi
echo "nenhum PV do tasks-prod com reclaimPolicy Delete ($(grep -c . <<<"$volumes" || true) PVs)"

claims=$(kubectl get pvc -n tasks-prod --context "$ctx" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.deletionTimestamp}{"\n"}{end}') ||
  { echo "não consegui listar os PVCs do tasks-prod no contexto $ctx" >&2; exit 1; }
leaving=$(awk '$2 != "" {print $1 " (desde " $2 ")"}' <<<"$claims")
if [ -n "$leaving" ]; then
  echo "PVCs do tasks-prod marcados para remoção: $(tr '\n' ' ' <<<"$leaving")" >&2
  echo "cada um some quando o pod que o usa sair, e um sync que troque o pod subiria com o volume vazio; veja \"PVC do prod apagado\" em docs/runbooks/backup.md" >&2
  exit 1
fi
echo "nenhum PVC do tasks-prod marcado para remoção"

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
