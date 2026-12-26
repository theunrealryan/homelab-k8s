#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
hang_pid=""
trap 'if [ -n "$hang_pid" ]; then kill "$hang_pid" 2>/dev/null || true; fi; rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin" "$work/tmp" "$work/backups"
sed "s|/backups|@BACKUPS@|g; s|/tmp|@TMP@|g; s|@BACKUPS@|$work/backups|g; s|@TMP@|$work/tmp|g" "$repo/k8s/base/postgres-backup.sh" >"$work/backup.sh"

for name in initdb createdb pg_ctl pg_restore; do
  printf '#!/bin/sh\nexit 0\n' >"$work/bin/$name"
done

cat >"$work/bin/pg_isready" <<'EOF'
#!/bin/sh
[ -n "${STUB_DOWN:-}" ] || exit 0
echo x >>"$STUB_CALLS"
[ "$(wc -l <"$STUB_CALLS")" -gt "$STUB_DOWN" ]
EOF

mkdir "$work/fast"
cat >"$work/fast/sleep" <<'EOF'
#!/bin/sh
if [ "$1" = 1 ]; then echo x >>"$STUB_CLOCK"; exit 0; fi
exec "$REAL_SLEEP" "$@"
EOF
REAL_SLEEP=$(command -v sleep)
export REAL_SLEEP

cat >"$work/fast/date" <<'EOF'
#!/bin/sh
if [ "$1" = +%s ]; then echo "$(($(wc -l <"$STUB_CLOCK") * 10))"; exit 0; fi
exec "$REAL_DATE" "$@"
EOF
REAL_DATE=$(command -v date)
export REAL_DATE
: >"$work/clock.late"
: >"$work/clock.never"

cat >"$work/bin/psql" <<'EOF'
#!/bin/sh
case "$*" in
  *--host*) echo "${STUB_RESTORED:-5}" ;;
  *) echo snap-1; echo 5; cat >/dev/null ;;
esac
EOF

cat >"$work/bin/pg_dump" <<'EOF'
#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    --file=*) file="${arg#--file=}" ;;
  esac
done
echo dump >"$file"
if [ -n "${STUB_HANG:-}" ]; then
  echo $$ >"$STUB_HANG"
  exec sleep 600
fi
EOF
chmod +x "$work/bin/"* "$work/fast/"*

verdict() {
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: esperado $2, obtido $3"; fails=$((fails + 1)); fi
}

exists() { if [ -e "$1" ]; then echo 1; else echo 0; fi; }

old="$work/backups/tasks-20250101T000000Z.dump.partial"
recent="$work/backups/tasks-20250102T000000Z.dump.partial"
other="$work/backups/other.partial"
touch -d '20 minutes ago' "$old" "$other"
touch "$recent" "$work/backups/tasks-20250101T000000Z.dump" "$work/backups/tasks-20250102T000000Z.dump"

rc=0
env PATH="$work/bin:$PATH" KEEP=2 sh "$work/backup.sh" >"$work/out.txt" 2>&1 || rc=$?
verdict "execução normal termina com 0" 0 "$rc"
verdict ".partial de 20 min atrás é apagado no começo" 0 "$(exists "$old")"
verdict ".partial recente fica, pode ser de um job em andamento" 1 "$(exists "$recent")"
verdict "arquivo fora do padrão tasks-*.dump.partial fica" 1 "$(exists "$other")"
verdict "KEEP=2 com 3 dumps apaga só o mais antigo" "0 1 2" "$(exists "$work/backups/tasks-20250101T000000Z.dump") $(exists "$work/backups/tasks-20250102T000000Z.dump") $(find "$work/backups" -maxdepth 1 -name 'tasks-*.dump' | wc -l | tr -d ' ')"
verdict "o .partial desta execução não sobra" 2 "$(find "$work/backups" -maxdepth 1 -name '*.partial' | wc -l | tr -d ' ')"

rm -f "$work"/backups/*
rc=0
env PATH="$work/bin:$PATH" STUB_RESTORED=4 sh "$work/backup.sh" >"$work/out.txt" 2>&1 || rc=$?
verdict "restore com contagem diferente da do snapshot falha e diz as duas" "1 1" "$rc $(grep -c 'restore com 4 tarefas, o snapshot do dump tem 5' "$work/out.txt" || true)"
verdict "restore com contagem diferente não deixa dump" 0 "$(find "$work/backups" -maxdepth 1 -name 'tasks-*' | wc -l | tr -d ' ')"

env PATH="$work/bin:$PATH" STUB_HANG="$work/pgdump.pid" sh "$work/backup.sh" >"$work/out.txt" 2>&1 &
job=$!
for _ in $(seq 1 50); do
  if [ -s "$work/pgdump.pid" ] && [ -n "$(find "$work/backups" -maxdepth 1 -name '*.partial')" ]; then break; fi
  sleep 0.2
done
hang_pid=$(cat "$work/pgdump.pid" 2>/dev/null || true)
verdict "o pg_dump simulado criou o .partial" 1 "$(find "$work/backups" -maxdepth 1 -name '*.partial' | wc -l | tr -d ' ')"
kill -TERM "$job"
for _ in $(seq 1 25); do
  if ! kill -0 "$job" 2>/dev/null; then break; fi
  sleep 0.2
done
if kill -0 "$job" 2>/dev/null; then alive=1; else alive=0; fi
verdict "TERM encerra o script com o pg_dump ainda rodando" 0 "$alive"
verdict "TERM apaga o .partial" 0 "$(find "$work/backups" -maxdepth 1 -name '*.partial' | wc -l | tr -d ' ')"
if [ "$alive" -eq 1 ]; then kill -KILL "$job" 2>/dev/null || true; fi

rm -f "$work"/backups/*
rc=0
env PATH="$work/fast:$work/bin:$PATH" STUB_CLOCK="$work/clock.late" STUB_DOWN=59 STUB_CALLS="$work/calls.late" sh "$work/backup.sh" >"$work/out.txt" 2>&1 || rc=$?
verdict "Postgres que só responde aos 590 s ainda é copiado" 0 "$rc"
verdict "o dump do Postgres atrasado existe" 1 "$(find "$work/backups" -maxdepth 1 -name 'tasks-*.dump' | wc -l | tr -d ' ')"

rm -f "$work"/backups/*
rc=0
env PATH="$work/fast:$work/bin:$PATH" STUB_CLOCK="$work/clock.never" STUB_DOWN=1000 STUB_CALLS="$work/calls.never" sh "$work/backup.sh" >"$work/out.txt" 2>&1 || rc=$?
verdict "Postgres que não responde no prazo falha o job" 1 "$rc"
verdict "a falha diz que o Postgres não respondeu no prazo" 1 "$(grep -c 'postgres não respondeu em 600 s' "$work/out.txt" || true)"
verdict "sem Postgres não sobra dump" 0 "$(find "$work/backups" -maxdepth 1 -name 'tasks-*' | wc -l | tr -d ' ')"

if [ "$fails" -ne 0 ]; then
  echo "$fails verificação(ões) falharam" >&2
  exit 1
fi
echo "todas as verificações passaram"
