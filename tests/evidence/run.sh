#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export RUNNER_TEMP="$work" GITHUB_STEP_SUMMARY="$work/summary.md"
summary="$GITHUB_STEP_SUMMARY"
digest=$(printf 'a%.0s' $(seq 1 64))
fails=0

check() {
  local label="$1"
  shift
  if "$@"; then
    echo "ok: $label"
  else
    echo "FALHOU: $label" >&2
    sed 's/^/  | /' "$summary" >&2
    fails=1
  fi
}
has() { grep -qF -- "$1" "$summary"; }
lacks() { ! has "$1"; }
before_details() { grep -qF -- "$1" < <(sed '/<details>/,$d' "$summary"); }
wrap() {
  : >"$summary"
  rc=0
  out=$(bash "$here/summary.sh" "$1" bash -c "$2") || rc=$?
}

wrap "passo verde" "echo 'ok: bloqueado sha256:$digest'; echo 'LINE 1: senha no meio da saída' >&2; echo fim"
check "código 0 preservado" [ "$rc" = 0 ]
check "saída intacta no log" [ "$out" = "ok: bloqueado sha256:$digest"$'\n'"LINE 1: senha no meio da saída"$'\n'"fim" ]
check "título com o resultado" has "### passo verde: passou em "
check "linha de prova com o digest encurtado" has "ok: bloqueado sha256:aaaaaaaaaaaa…"
check "linha fora do filtro não entra" lacks "senha no meio"

wrap "passo vermelho" "echo 'ok: primeiro'; echo 'FALHOU: segundo' >&2; for i in 1 2 3 4 5 6; do echo \"resto \$i\"; done; exit 3"
check "código de saída do comando preservado" [ "$rc" = 3 ]
check "título com a falha" has "### passo vermelho: falhou em "
check "linha da falha fora do details" before_details "FALHOU: segundo"
check "linha de prova mantida" has "ok: primeiro"

wrap "erro sem prefixo" "echo 'restore voltou com 0 tarefas' >&2; echo 'LINE 1: PASSWORD' >&2; exit 1"
check "erro sem prefixo aparece" before_details "restore voltou com 0 tarefas"
check "trecho de SQL não entra" lacks "PASSWORD"

wrap "saída colorida" "printf '\\033[1mNo changes.\\033[0m Your infrastructure matches\\n'; printf -- '- Installed hashicorp/helm\\n'; printf '\\033[31m│ Error: \\033[0mprovider\\n'; for i in 1 2 3 4 5 6; do echo \"resto \$i\"; done; exit 1"
check "linha de prova colorida casa com o filtro" has "No changes. Your infrastructure matches"
check "erro colorido fora do details" before_details "│ Error: provider"
check "lista de providers fora do bloco de falha" lacks "Installed hashicorp"

: >"$summary"
rc=0
out=$(env -u GITHUB_STEP_SUMMARY bash "$here/summary.sh" "fora do CI" bash -c "echo só a saída; exit 4") || rc=$?
check "sem GITHUB_STEP_SUMMARY só roda o comando" [ "$rc $out" = "4 só a saída" ]
check "sem GITHUB_STEP_SUMMARY não escreve" [ ! -s "$summary" ]

workflow="$repo/.github/workflows/bootstrap.yml"
steps=$(grep -c 'run: bash tests/evidence/summary.sh "' "$workflow")
: >"$work/evidence-started"
: >"$work/evidence-done"
: >"$summary"
bash "$here/summary.sh" --pending "$workflow"
check "o workflow tem passos embrulhados" [ "$steps" -gt 0 ]
check "nenhum passo rodou: todos como não rodou" [ "$(grep -c ': não rodou$' "$summary")" = "$steps" ]

first=$(sed -n 's/^ *run: bash tests\/evidence\/summary\.sh "\([^"]*\)".*/\1/p' "$workflow" | head -n 1)
: >"$summary"
bash "$here/summary.sh" "$first" true >/dev/null
: >"$summary"
bash "$here/summary.sh" --pending "$workflow"
check "o passo que rodou sai da lista" [ "$(grep -c ': não rodou$' "$summary")" = "$((steps - 1))" ]

: >"$work/evidence-done"
bash "$here/summary.sh" "$first" false >/dev/null || true
: >"$summary"
bash "$here/summary.sh" --pending "$workflow"
check "o passo que falhou também sai da lista" lacks "$first"

: >"$work/evidence-done"
: >"$summary"
bash "$here/summary.sh" --pending "$workflow"
check "o passo cortado no meio aparece como interrompido" has "### $first: interrompido"

exit "$fails"
