#!/usr/bin/env bash
set -euo pipefail

changes=$(jq -rn '
  input.resource_changes // error("o plano não tem resource_changes")
  | .[]
  | select(.change.actions | IN(["no-op"], ["read"]) | not)
  | "plano: \(.change.actions | join("+")) \(.address)",
    (select(.type == "helm_release") | .change
      | select(.before.version and .after.repository and .before.version != .after.version)
      | "chart: \(.after.chart) \(.after.repository) \(.before.version) \(.after.version)")')
echo "${changes:-plano: nenhuma mudança}"

if grep -qE '^plano: [^ ]*delete' <<<"$changes"; then
  echo "FALHOU: o plano destrói ou recria recurso" >&2
  exit 1
fi
