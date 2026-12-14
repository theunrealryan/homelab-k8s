#!/usr/bin/env bash
set -euo pipefail

# renovate: datasource=docker depName=quay.io/prometheus/prometheus
image="${PROMETHEUS_IMAGE:-quay.io/prometheus/prometheus:v3.16.0@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd}"
here=$(cd "$(dirname "$0")" && pwd)
values="$here/../../infra/terraform/values/kube-prometheus-stack.yaml"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for group in homelab tasks-api; do
  if command -v yq >/dev/null 2>&1; then
    yq ".additionalPrometheusRulesMap[\"$group\"]" "$values" >"$work/$group.rules.yml"
  else
    python - "$values" "$work/$group.rules.yml" "$group" <<'PY'
import sys, yaml
values, out, group = sys.argv[1:]
rules = yaml.safe_load(open(values, encoding="utf-8"))["additionalPrometheusRulesMap"][group]
yaml.safe_dump(rules, open(out, "w", encoding="utf-8"), allow_unicode=True, sort_keys=False)
PY
  fi
done
cp "$here"/*.test.yml "$work/"
chmod 755 "$work"
chmod 644 "$work"/*.yml

mount="$work"
if command -v cygpath >/dev/null 2>&1; then mount=$(cygpath -w "$work"); fi

promtool() { MSYS_NO_PATHCONV=1 docker run --rm -v "$mount:/w:ro" -w /w --entrypoint promtool "$image" "$@"; }
promtool check rules homelab.rules.yml tasks-api.rules.yml
promtool test rules $(cd "$work" && ls *.test.yml)
