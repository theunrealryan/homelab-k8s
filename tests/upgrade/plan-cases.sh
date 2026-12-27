#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
fails=0

check() {
  local label="$1" want_rc="$2" want="$3" json="$4" got rc=0
  got=$(bash "$here/plan.sh" 2>/dev/null <<<"$json" | tr -d "\r") || rc=$?
  if [ "$rc" = "$want_rc" ] && [ "$got" = "$want" ]; then
    echo "ok: $label"
  else
    printf 'FALHOU: %s: esperado %s e [%s], veio %s e [%s]\n' "$label" "$want_rc" "$want" "$rc" "$got" >&2
    fails=1
  fi
}
plan() { jq -nc '{resource_changes: $ARGS.positional}' --jsonargs "$@"; }
change() { jq -nc --arg address "$1" --argjson actions "$2" '{address: $address, type: ($address | split(".")[0]), change: {actions: $actions, before: {data: "valor-sensível"}, after: {data: "valor-sensível"}}}'; }
release() {
  jq -nc --arg name "$1" --argjson repository "$2" --arg old "$3" --arg new "$4" '
    {address: "helm_release.\($name)", type: "helm_release", change: {actions: ["update"],
      before: {chart: $name, repository: $repository, version: $old, values: ["valor-sensível"]},
      after: {chart: $name, repository: $repository, version: $new, values: ["valor-sensível"]}}}'
}

same=$(change kubernetes_secret_v1.same '["no-op"]')
check "plano vazio passa" 0 "plano: nenhuma mudança" "$(plan "$same")"
check "leitura de data source passa" 0 "plano: nenhuma mudança" "$(plan "$(change data.http.x '["read"]')")"
check "update passa e mostra só ação e endereço" 0 "plano: update kubernetes_secret_v1.a" "$(plan "$same" "$(change kubernetes_secret_v1.a '["update"]')")"
check "create passa" 0 "plano: create helm_release.new" "$(plan "$(change helm_release.new '["create"]')")"
check "delete reprova" 1 "plano: delete kubernetes_secret_v1.a" "$(plan "$(change kubernetes_secret_v1.a '["delete"]')")"
check "replace que destrói antes reprova" 1 "plano: delete+create kubernetes_secret_v1.a" "$(plan "$(change kubernetes_secret_v1.a '["delete","create"]')")"
check "replace que cria antes reprova" 1 "plano: create+delete kubernetes_secret_v1.a" "$(plan "$(change kubernetes_secret_v1.a '["create","delete"]')")"
check "recurso com delete no nome passa" 0 "plano: update kubernetes_secret_v1.delete" "$(plan "$(change kubernetes_secret_v1.delete '["update"]')")"
check "chart com versão nova sai para a troca das CRDs" 0 $'plano: update helm_release.stack\nchart: stack https://charts.example 1.0.0 2.0.0' "$(plan "$(release stack '"https://charts.example"' 1.0.0 2.0.0)")"
check "chart com values novos e a mesma versão não sai" 0 "plano: update helm_release.stack" "$(plan "$(release stack '"https://charts.example"' 1.0.0 1.0.0)")"
check "chart local não sai" 0 "plano: update helm_release.local" "$(plan "$(release local null 0.1.0 0.2.0)")"
check "entrada vazia reprova" 5 "" ""
check "JSON que não é plano reprova" 5 "" "{}"

same_infra=$(BASE_SHA=HEAD bash "$here/run.sh") || true
if [[ "$same_infra" == "ok: "*"não há atualização para ensaiar" ]]; then
  echo "ok: infra/terraform igual termina cedo"
else
  echo "FALHOU: infra/terraform igual: veio [$same_infra]" >&2
  fails=1
fi

exit "$fails"
