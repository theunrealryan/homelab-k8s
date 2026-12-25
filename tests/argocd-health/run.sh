#!/usr/bin/env bash
set -euo pipefail

# renovate: datasource=docker depName=quay.io/argoproj/argocd
image="${ARGOCD_IMAGE:-quay.io/argoproj/argocd:v3.6.7@sha256:a7a33ec4006a976e962585ba7333777e5c065ba92e7860b4d5f8a91f6e826910}"
here=$(cd "$(dirname "$0")" && pwd)
values="$here/../../infra/terraform/values/argo-cd.yaml"
chart=$(sed -nE 's/^ *argo_cd *= *"([0-9.]+)"$/\1/p' "$here/../../infra/terraform/variables.tf")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git clone -q --depth 1 --filter=blob:none --no-checkout -c advice.detachedHead=false --branch "argo-cd-$chart" https://github.com/argoproj/argo-helm "$work/chart"
app=$(git -C "$work/chart" show HEAD:charts/argo-cd/Chart.yaml | sed -nE 's/^appVersion: (v[0-9.]+)$/\1/p')
tag="${image#*:}"
if [ -z "$app" ] || [ "${tag%@*}" != "$app" ]; then
  echo "FAIL the test runs Argo CD ${tag%@*}, chart argo-cd $chart installs ${app:-an unknown version}"
  exit 1
fi

key='resource.customizations.health.PersistentVolumeClaim'
if command -v yq >/dev/null 2>&1; then
  yq "{\"apiVersion\": \"v1\", \"kind\": \"ConfigMap\", \"metadata\": {\"name\": \"argocd-cm\", \"namespace\": \"argocd\"}, \"data\": {\"$key\": .configs.cm[\"$key\"]}}" \
    "$values" >"$work/argocd-cm.yaml"
else
  python - "$values" "$work/argocd-cm.yaml" "$key" <<'EOF'
import sys, yaml
values, out, key = sys.argv[1:]
script = yaml.safe_load(open(values, encoding="utf-8"))["configs"]["cm"][key]
yaml.safe_dump({"apiVersion": "v1", "kind": "ConfigMap",
                "metadata": {"name": "argocd-cm", "namespace": "argocd"},
                "data": {key: script}}, open(out, "w"))
EOF
fi
test -s "$work/argocd-cm.yaml"
cp "$here"/*--*.yaml "$work/"
chmod 755 "$work"
chmod 644 "$work"/*.yaml

mount="$work"
if command -v cygpath >/dev/null 2>&1; then mount=$(cygpath -w "$work"); fi

failed=0
for f in "$here"/*--*.yaml; do
  name=$(basename "$f")
  want=${name%%--*}
  out=$(MSYS_NO_PATHCONV=1 docker run --rm -v "$mount:/w:ro" --entrypoint argocd "$image" \
    admin settings resource-overrides health "/w/$name" --argocd-cm-path /w/argocd-cm.yaml 2>&1) || true
  got=$(printf '%s\n' "$out" | sed -n 's/^STATUS: //p')
  if [ "$got" = "$want" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: esperado $want, veio ${got:-nada}"
    printf '%s\n' "$out" | tail -5
    failed=1
  fi
done
exit "$failed"
