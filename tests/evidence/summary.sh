#!/usr/bin/env bash
set -uo pipefail

usage='uso: summary.sh <título> <comando...> | summary.sh --pending <workflow>'

if [ "${1:-}" = --pending ]; then
  workflow="${2:?$usage}"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || exit 0
  while IFS= read -r title; do
    if grep -qxF "$title" "$RUNNER_TEMP/evidence-done" 2>/dev/null; then continue; fi
    state='não rodou'
    if grep -qxF "$title" "$RUNNER_TEMP/evidence-started" 2>/dev/null; then state=interrompido; fi
    printf '### %s: %s\n\n' "$title" "$state" >>"$GITHUB_STEP_SUMMARY"
  done < <(sed -n 's/^ *run: bash tests\/evidence\/summary\.sh "\([^"]*\)".*/\1/p' "$workflow")
  exit 0
fi

title="${1:?$usage}"
shift
[ -n "${GITHUB_STEP_SUMMARY:-}" ] || exec "$@"

log=$(mktemp)
trap 'rm -f "$log"' EXIT
printf '%s\n' "$title" >>"$RUNNER_TEMP/evidence-started"

start=$SECONDS
"$@" 2>&1 | tee "$log"
rc=${PIPESTATUS[0]}
took=$((SECONDS - start))

proof=(
  -e '^ok: '
  -e '^== '
  -e '^\[[0-9]+s\] '
  -e '^smoke ok: '
  -e '^papel [a-z_]+ pronto em '
  -e '^backup .* restore verified'
  -e '^tarefas antes do backup: '
  -e '^papéis tasks_app em pg_roles antes do restore: '
  -e '^conexões da API como tasks_app: '
  -e 'No changes\. Your infrastructure matches'
  -e '^RPO medido: '
  -e '^tarefas no instante antes do DELETE: '
  -e '^falhas do archive_command: '
  -e '^tarefas recuperadas do arquivo do volume perdido '
  -e '^PITR ok'
  -e '^política de admissão '
  -e '^postgres-provenance com mode: '
  -e '^namespace tasks-prod com '
  -e '^atestado de proveniência verificado '
  -e '^PVs do tasks-prod: '
  -e '^Succeeded '
  -e '^controles de rede, '
  -e '^volume do audit log: '
  -e '^audit log conferido '
  -e '^cluster sem internet conferido '
  -e '^[0-9]+ consultas, '
  -e '^[0-9]+ sem exceção, '
  -e '^todos os seletores '
  -e '^senha (nova do Secret|antiga): '
  -e '^conexões do tasks_app vindas do pod novo '
  -e '^gravações confirmadas com 201: '
  -e '^GET /ready '
  -e '^POST /tasks, '
  -e '^ensaio de rotação: '
  -e '^resposta ao cliente: '
  -e '^alerta da sonda ensaiado '
  -e '^volta com um sync preso ensaiada '
)

clean() { sed -E 's/\x1b\[[0-9;]*m//g' "$log"; }
shorten() { LC_ALL=C.UTF-8 sed -E 's/(sha256:[0-9a-f]{12})[0-9a-f]{52}/\1…/g; s/^(.{240}).+/\1…/'; }
failure() {
  {
    clean | grep -E '^(FALHOU|[0-9]+ falhas:|- |error: |Error|│ Error)' | grep -vE '^- (Reusing|Finding|Installing|Installed) ' | head -n 40
    clean | grep . | grep -vE '^LINE [0-9]+:' | tail -n 5
  } | awk '!seen[$0]++' | shorten
}

{
  if [ "$rc" -eq 0 ]; then
    printf '### %s: passou em %s s\n\n' "$title" "$took"
  else
    printf '### %s: falhou em %s s (código %s)\n\n~~~~text\n%s\n~~~~\n\n' "$title" "$took" "$rc" "$(failure)"
  fi
  lines=$(clean | grep -E "${proof[@]}" | grep -v '^== IP de cada container' | head -n 200 | shorten)
  if [ -n "$lines" ]; then
    printf '<details><summary>Linhas de prova</summary>\n\n~~~~text\n%s\n~~~~\n\n</details>\n\n' "$lines"
  fi
} >>"$GITHUB_STEP_SUMMARY"
printf '%s\n' "$title" >>"$RUNNER_TEMP/evidence-done"

exit "$rc"
