#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="${K3S_PATCH_SCRIPT:-$here/../../scripts/k3s-patch.sh}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
digest=$(printf 'a%.0s' {1..64})
failed=0

cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
if [ -n "${STUB_CURL_RC:-}" ]; then exit "$STUB_CURL_RC"; fi
printf '%s' "$STUB_BODY"
STUB
chmod +x "$work/bin/curl"

channel() {
  jq -cn --arg id "$1" --arg latest "$2" --arg newest "${3-v1.37.4+k3s1}" \
    '{data: [{id: "stable", latest: "v1.36.8+k3s1"}, {id: "latest", latest: $newest}, {id: "v1.3", latest: "v1.3.99+k3s1"}, {id: $id, latest: $latest}]}'
}

pin() { printf 'servers: 1\nimage: rancher/k3s:%s@sha256:%s\n' "$1" "$digest" >"$work/k3d.yaml"; }

check() {
  local name="$1" want="$2" text="$3" got=ok out rc=0
  out=$(PATH="$work/bin:$PATH" bash "$script" "$work/k3d.yaml" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then got=falha; elif grep -q '^::warning' <<<"$out"; then got=aviso; fi
  if [ "$got" = "$want" ] && grep -qF -- "$text" <<<"$out" && { [ "$want" = ok ] || ! grep -q 'em dia no canal' <<<"$out"; }; then
    echo "ok   $name"
  else
    echo "FAIL $name: esperado $want com \"$text\", veio $got: $out"
    failed=1
  fi
}

export STUB_BODY STUB_CURL_RC=
STUB_BODY=$(channel v1.35 v1.35.12+k3s1)
pin v1.35.5-k3s1
check "versão antiga avisa" aviso "K3s v1.35.12+k3s1 saiu no canal v1.35 e cluster/k3d.yaml usa v1.35.5+k3s1"
pin v1.35.12-k3s1
check "versão atual não avisa" ok "usa v1.35.12+k3s1"
pin v1.35.13-k3s1
check "versão à frente do canal não avisa" ok "usa v1.35.13+k3s1"
pin v1.34.3-k3s1
check "minor sem canal falha" falha "não traz o canal v1.34"

STUB_BODY=$(channel v1.35 v1.35.10+k3s1)
pin v1.35.9-k3s1
check "patch 10 é mais novo que o 9" aviso "K3s v1.35.10+k3s1 saiu"
STUB_BODY=$(channel v1.35 v1.35.12+k3s2)
pin v1.35.12-k3s1
check "revisão nova do mesmo patch avisa" aviso "K3s v1.35.12+k3s2 saiu"

STUB_BODY=$(channel v1.34 v1.34.13+k3s1)
pin v1.34.13-k3s1
check "minor três atrás avisa mesmo com o patch atual" aviso "o K3s já está no v1.37"
pin v1.34.3-k3s1
check "minor três atrás com patch antigo avisa do patch" aviso "K3s v1.34.13+k3s1 saiu"
check "minor três atrás com patch antigo avisa do minor" aviso "o K3s já está no v1.37"
STUB_BODY=$(channel v1.35 v1.35.12+k3s1 v1.38.0+k3s1)
pin v1.35.12-k3s1
check "minor passa a avisar quando sai o terceiro depois dele" aviso "o K3s já está no v1.38"
for newest in "" v1.38 v2.0.0+k3s1 $'v1.37.4+k3s1\n::notice::x'; do
  STUB_BODY=$(channel v1.35 v1.35.12+k3s1 "$newest")
  check "canal latest inválido (${newest%%$'\n'*}) falha" falha "o canal latest de"
done
STUB_BODY='{"data": [{"id": "v1.35", "latest": "v1.35.12+k3s1"}]}'
check "resposta sem o canal latest falha" falha "o canal latest de"

for rc in 6 22 28; do
  STUB_CURL_RC=$rc
  check "consulta com erro $rc do curl falha" falha "a consulta a"
done
STUB_CURL_RC=
STUB_BODY=
check "resposta vazia falha" falha "não traz o canal v1.35"
STUB_BODY='<html>502</html>'
check "resposta que não é JSON falha" falha "não traz o canal v1.35"
STUB_BODY=$(channel v1.35 v1.36.8+k3s1)
check "canal com outro minor falha" falha "não traz uma versão v1.35.x"
STUB_BODY=$(channel v1.35 $'v1.35.12+k3s1\n::notice::x')
check "versão com quebra de linha falha" falha "não traz uma versão v1.35.x"
STUB_BODY=$(channel v1.35 "")
check "canal sem versão falha" falha "não traz uma versão v1.35.x"

STUB_BODY=$(channel v1.35 v1.35.12+k3s1)
pin latest
check "imagem sem versão falha" falha "não achei uma única imagem"
printf 'image: rancher/k3s:v1.35.12-k3s1\n' >"$work/k3d.yaml"
check "imagem sem digest falha" falha "não achei uma única imagem"

exit "$failed"
