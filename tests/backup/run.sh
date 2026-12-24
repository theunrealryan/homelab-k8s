#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin" "$work/scripts" "$work/infra/terraform"
cp "$repo/scripts/restore.sh" "$repo/scripts/offsite-backup.sh" "$work/scripts/"
printf '#!/usr/bin/env bash\nexit 0\n' >"$work/scripts/app-role.sh"

cat >"$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >>"$STUB_LOG"
if [ "$(grep -c '^kubectl ' "$STUB_LOG")" -le "${STUB_API_DOWN:-0}" ]; then exit 1; fi
case "$*" in
  *"pg_restore --list"*) cat >/dev/null ;;
  *"pg_restore -U postgres"*) cat >/dev/null ;;
  *psql*) echo 3 ;;
  *"get deploy tasks-api"*) printf '%s' "$STUB_REPLICAS" ;;
  *"get secret postgres-api"*) echo secret/postgres-api ;;
  *"get pvc"*) echo pv-1 ;;
  *nodeSelectorTerms*) echo node-1 ;;
  *spec.local.path*) echo /data ;;
esac
exit 0
EOF

cat >"$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$STUB_LOG"
case "$1" in
  exec)
    if [ "$2" = "-i" ]; then cat >/dev/null; exit 0; fi
    echo tasks-20260101T000000Z.dump
    if [ -n "${STUB_RECENT:-}" ] && [ "$(grep -c '^docker exec node-1 ls' "$STUB_LOG")" -gt "${STUB_RECENT_AFTER:-0}" ]; then
      echo "$STUB_RECENT"
    fi
    ;;
  cp)
    f="${2##*/}"
    if [ "$f" = "${STUB_EMPTY:-}" ]; then : >"${@: -1}/$f"; else echo dump >"${@: -1}/$f"; fi
    ;;
esac
exit 0
EOF

cat >"$work/bin/age" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 1 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -R) shift 2 ;;
    *) break ;;
  esac
done
cp "$1" "$out"
EOF
printf '#!/usr/bin/env bash\necho "sleep $*" >>"$STUB_LOG"\n' >"$work/bin/sleep"
chmod +x "$work/bin/kubectl" "$work/bin/docker" "$work/bin/age" "$work/bin/sleep"
printf 'age1stub\n' >"$work/recipient.txt"
echo dump >"$work/restore.dump"

rc=0
log="$work/calls.log"
export STUB_LOG="$log"

verdict() {
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: esperado $2, obtido $3"; fails=$((fails + 1)); fi
}

run_restore() {
  : >"$log"
  rc=0
  local extra=()
  if [ -n "${2:-}" ]; then extra=(REPLICAS="$2"); fi
  env -u REPLICAS PATH="$work/bin:$PATH" STUB_REPLICAS="$1" "${extra[@]}" \
    bash "$work/scripts/restore.sh" tasks-dev "$work/restore.dump" ctx >"$work/out.txt" 2>&1 || rc=$?
}

scale_calls() { grep -c ' scale ' "$log" || true; }

run_restore 2
verdict "restore com 2 réplicas termina com 0" 0 "$rc"
verdict "restore com 2 réplicas escala duas vezes" 2 "$(scale_calls)"
verdict "restore com 2 réplicas devolve 2" 1 "$(grep -c 'scale deploy/tasks-api --replicas=2' "$log" || true)"

run_restore 0
verdict "restore com 0 réplicas aborta" 1 "$rc"
verdict "restore com 0 réplicas não escala nada" 0 "$(scale_calls)"
verdict "restore com 0 réplicas não chama o pg_restore de verdade" 0 "$(grep -c 'pg_restore -U postgres' "$log" || true)"

run_restore 0 3
verdict "restore com 0 réplicas e REPLICAS=3 termina com 0" 0 "$rc"
verdict "restore com 0 réplicas e REPLICAS=3 devolve 3" 1 "$(grep -c 'scale deploy/tasks-api --replicas=3' "$log" || true)"

run_restore 2 4
verdict "REPLICAS=4 vale mais que as 2 réplicas lidas" 1 "$(grep -c 'scale deploy/tasks-api --replicas=4' "$log" || true)"

run_restore 2 abc
verdict "REPLICAS inválido aborta" 1 "$rc"
verdict "REPLICAS inválido não escala nada" 0 "$(scale_calls)"

run_restore 0 0
verdict "REPLICAS=0 aborta" 1 "$rc"

state="$work/infra/terraform/terraform.tfstate"

run_offsite() {
  : >"$log"
  rc=0
  dest="$work/off"
  rm -rf "$dest"
  mkdir -p "$dest"
  env -u TF_STATE WAIT_MINUTES=0 "$@" PATH="$work/bin:$PATH" OFFSITE_DIR="$dest" AGE="$work/bin/age" \
    AGE_RECIPIENTS_FILE="$work/recipient.txt" STUB_REPLICAS=1 \
    bash "$work/scripts/offsite-backup.sh" tasks-dev >"$work/out.txt" 2>&1 || rc=$?
}

metric_writes() { grep -c 'docker exec -i' "$log" || true; }
state_copies() { find "$dest/terraform" -name 'terraform-*.tfstate.age' 2>/dev/null | wc -l | tr -d ' '; }

rm -f "$state"
run_offsite
verdict "state ausente falha" 1 "$rc"
verdict "state ausente não grava last-success" 0 "$(test -e "$dest/last-success" && echo 1 || echo 0)"
verdict "state ausente não atualiza a métrica" 0 "$(metric_writes)"
verdict "state ausente registra a falha no log" 1 "$(grep -c 'falha no state do Terraform' "$dest/offsite-backup.log" || true)"

: >"$state"
run_offsite
verdict "state vazio falha" 1 "$rc"
verdict "state vazio não atualiza a métrica" 0 "$(metric_writes)"

run_offsite TF_STATE=
verdict "TF_STATE vazio desliga a cópia do state e termina com 0" 0 "$rc"
verdict "TF_STATE vazio não copia o state" 0 "$(state_copies)"
verdict "TF_STATE vazio ainda grava last-success" 1 "$(test -e "$dest/last-success" && echo 1 || echo 0)"
verdict "TF_STATE vazio atualiza a métrica" 1 "$(metric_writes)"

printf '{"version":4}\n' >"$state"
run_offsite
sum=$(sha256sum "$state" | cut -d' ' -f1)
verdict "state presente termina com 0" 0 "$rc"
verdict "state presente é copiado uma vez" 1 "$(state_copies)"
verdict "state presente grava o sha256" "$sum" "$(cat "$dest/terraform/last.sha256" 2>/dev/null || true)"
verdict "state presente copia o dump" 1 "$(test -e "$dest/tasks-dev/tasks-20260101T000000Z.dump.age" && echo 1 || echo 0)"
verdict "state presente grava last-success" 1 "$(test -e "$dest/last-success" && echo 1 || echo 0)"
verdict "state presente atualiza a métrica" 1 "$(metric_writes)"

other="$work/other.tfstate"
printf '{"version":4}\n' >"$other"
rm -f "$state"
run_offsite TF_STATE="$other"
verdict "TF_STATE aponta para outro arquivo e copia" 1 "$(state_copies)"
verdict "TF_STATE aponta para outro arquivo e termina com 0" 0 "$rc"

recent="tasks-$(date -u +%Y%m%dT%H%M%SZ).dump"
has_copy() { test -e "$dest/tasks-dev/$1.age" && echo 1 || echo 0; }
sleeps() { grep -c '^sleep ' "$log" || true; }

run_offsite TF_STATE= WAIT_MINUTES=1 STUB_API_DOWN=2 STUB_RECENT="$recent" STUB_RECENT_AFTER=2
verdict "cluster ainda subindo: espera e termina com 0" 0 "$rc"
verdict "cluster ainda subindo: copia o dump que apareceu depois" 1 "$(has_copy "$recent")"
verdict "cluster ainda subindo: esperou 4 vezes" 4 "$(sleeps)"
verdict "cluster ainda subindo: registra a espera uma vez" 1 "$(grep -c 'esperando o cluster e um dump' "$dest/offsite-backup.log" || true)"

run_offsite TF_STATE= WAIT_MINUTES=1 STUB_RECENT="$recent"
verdict "com dump recente não espera" 0 "$(sleeps)"

run_offsite TF_STATE= STUB_API_DOWN=1000
verdict "cluster fora até o fim da espera falha" 1 "$rc"
verdict "cluster fora até o fim da espera não atualiza a métrica" 0 "$(metric_writes)"

run_offsite TF_STATE=
verdict "sem dump recente até o fim da espera copia o que há" 1 "$(has_copy tasks-20260101T000000Z.dump)"
verdict "sem dump recente até o fim da espera termina com 0" 0 "$rc"

run_offsite TF_STATE= STUB_RECENT="$recent" STUB_EMPTY=tasks-20260101T000000Z.dump
verdict "dump vazio falha a rodada" 1 "$rc"
verdict "dump vazio não é copiado" 0 "$(has_copy tasks-20260101T000000Z.dump)"
verdict "dump vazio não impede a cópia do seguinte" 1 "$(has_copy "$recent")"
verdict "dump vazio aparece no log" 1 "$(grep -c 'falha ao copiar tasks-dev/tasks-20260101T000000Z.dump' "$dest/offsite-backup.log" || true)"
verdict "dump vazio não atualiza a métrica" 0 "$(metric_writes)"

run_offsite TF_STATE= WAIT_MINUTES=abc
verdict "WAIT_MINUTES inválido aborta" 1 "$rc"

if [ "$fails" -ne 0 ]; then
  echo "$fails verificação(ões) falharam" >&2
  exit 1
fi
echo "todas as verificações passaram"
