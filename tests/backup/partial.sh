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

for name in pg_isready initdb createdb pg_ctl pg_restore; do
  printf '#!/bin/sh\nexit 0\n' >"$work/bin/$name"
done

cat >"$work/bin/psql" <<'EOF'
#!/bin/sh
case "$*" in
  *--host*) echo 5 ;;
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
chmod +x "$work/bin/"*

verdict() {
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: esperado $2, obtido $3"; fails=$((fails + 1)); fi
}

exists() { if [ -e "$1" ]; then echo 1; else echo 0; fi; }

old="$work/backups/tasks-20250101T000000Z.dump.partial"
recent="$work/backups/tasks-20250102T000000Z.dump.partial"
other="$work/backups/other.partial"
touch -d '20 minutes ago' "$old" "$other"
touch "$recent"

rc=0
env PATH="$work/bin:$PATH" sh "$work/backup.sh" >"$work/out.txt" 2>&1 || rc=$?
verdict "execução normal termina com 0" 0 "$rc"
verdict ".partial de 20 min atrás é apagado no começo" 0 "$(exists "$old")"
verdict ".partial recente fica, pode ser de um job em andamento" 1 "$(exists "$recent")"
verdict "arquivo fora do padrão tasks-*.dump.partial fica" 1 "$(exists "$other")"
verdict "o dump final existe" 1 "$(find "$work/backups" -maxdepth 1 -name 'tasks-*.dump' | wc -l | tr -d ' ')"
verdict "o .partial desta execução não sobra" 2 "$(find "$work/backups" -maxdepth 1 -name '*.partial' | wc -l | tr -d ' ')"

rm -f "$work"/backups/*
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

if [ "$fails" -ne 0 ]; then
  echo "$fails verificação(ões) falharam" >&2
  exit 1
fi
echo "todas as verificações passaram"
