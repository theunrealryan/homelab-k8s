#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
comp="$repo/k8s/components/wal-archive"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin"
cat >"$work/bin/pg_isready" <<'EOS'
#!/bin/sh
echo pg_isready >>"${CALLS:-/dev/null}"
exit 0
EOS
cat >"$work/bin/psql" <<'EOS'
#!/bin/sh
echo psql >>"${CALLS:-/dev/null}"
case "$*" in
  *last_failed_time*) echo "${STUB_SYSID:-111}|f" ;;
  *system_identifier*) echo "${STUB_SYSID:-111}" ;;
esac
EOS
cat >"$work/bin/pg_basebackup" <<'EOS'
#!/bin/sh
while [ "$#" -gt 0 ]; do
  case "$1" in -D) dir=$2; shift ;; esac
  shift
done
mkdir -p "$dir"
[ -z "${STUB_BASE_WAIT:-}" ] || { touch "$STUB_BASE_WAIT"; exec sleep 20; }
printf 'START WAL LOCATION: 0/5000028 (file 000000010000000000000005)\n' >"$dir/backup_label"
head -c "$((${STUB_BASE_KB:-1024} * 1024))" /dev/zero >"$dir/data"
EOS
cat >"$work/bin/pg_verifybackup" <<'EOS'
#!/bin/sh
[ "${STUB_VERIFY:-ok}" = ok ]
EOS
cat >"$work/bin/rm" <<'EOS'
#!/bin/sh
for last; do :; done
[ -z "${RM_CALLS:-}" ] || echo "${last##*/}" >>"$RM_CALLS"
PATH=/usr/bin:/bin exec rm "$@"
EOS
chmod +x "$work/bin/"*

stamp() { date -u -d "$1 ago" +%Y%m%dT%H%M%SZ; }

mk_base() {
  mkdir -p "$1/$2"
  printf 'START WAL LOCATION: 0/3000028 (file 000000010000000000000003)\n' >"$1/$2/backup_label"
  head -c "$((${3:-1024} * 1024))" /dev/zero >"$1/$2/data"
}

new_root() {
  root="$work/$1"
  rm -rf "$root" "$work"/state.*
  mkdir -p "$root/111/wal"
  touch "$root/111/wal/000000010000000000000003.gz" "$root/111/wal/000000010000000000000004.gz"
}

run_tick() {
  env PATH="$work/bin:$PATH" ARCHIVE_ROOT="$root" WAL_SCRIPTS="$comp" WALCTL_STATE="$work/state" WALCTL_ONCE=1 \
    BASE_INTERVAL_HOURS=24 BASE_KEEP=2 "$@" sh "$comp/walctl.sh" 2>&1
}

check() {
  if ! eval "$2"; then
    echo "FALHOU: $1" >&2
    fails=1
  else
    echo "ok: $1"
  fi
}

cat >"$work/bin/pg_controldata" <<'EOS'
#!/bin/sh
echo "Database system identifier:           111"
EOS
cat >"$work/bin/sync" <<'EOS'
#!/bin/sh
echo "$@" >>"$SYNC_CALLS"
[ -z "${STUB_SYNC_FAIL:-}" ] || exit 1
[ -z "${STUB_SYNC_KILL:-}" ] || [ ! -d "$1" ] || kill -9 "$PPID"
EOS
chmod +x "$work/bin/"*
sed "s|/wal-archive/|$work/archive/|" "$comp/archive.sh" >"$work/archive.sh"
head -c 100000 /dev/urandom >"$work/segment"
archive() { env PATH="$work/bin:$PATH" SYNC_CALLS="$work/calls-sync" "$@" sh "$work/archive.sh" "$work/segment" 000000010000000000000001; }
archive STUB_SYNC_KILL=1 2>/dev/null || true
: >"$work/calls-sync"
check "segmento já arquivado, com o script morto antes do sync do diretório, é aceito na repetição" '[ -f "$work/archive/111/wal/000000010000000000000001.gz" ] && archive'
check "a repetição persiste o segmento e o diretório antes de confirmar" 'grep -q "000000010000000000000001.gz $work/archive/111/wal$" "$work/calls-sync"'
check "a repetição não confirma quando o sync falha" '! archive STUB_SYNC_FAIL=1'
head -c 100000 /dev/urandom >"$work/segment"
check "segmento já arquivado com outro conteúdo é recusado" '! archive'
rm "$work/bin/sync"

new_root foreign
mk_base "$root/111/base" "$(stamp '2 hours')" 1024
mk_base "$root/111/base" "$(stamp '1 hour')" 1024
mkdir -p "$root/999/wal"
head -c $((6 * 1024 * 1024)) /dev/zero >"$root/999/wal/000000010000000000000009.gz"
touch -d '30 days ago' "$root/999/wal/000000010000000000000009.gz" "$root/999/wal" "$root/999"
out=$(run_tick ARCHIVE_CAPACITY_MB=3)
echo "$out"
check "o arquivo de outro identificador sem escrita há 30 dias continua lá" '[ -f "$root/999/wal/000000010000000000000009.gz" ]'
check "o arquivo de outro identificador não conta no orçamento do atual: as 2 bases ficam" '[ "$(ls "$root/111/base" | wc -l)" -eq 2 ]'

new_root verify-fails
mk_base "$root/111/base" "$(stamp '3 days')" 1024
mk_base "$root/111/base" "$(stamp '2 days')" 1024
before=$(ls "$root/111/base")
out=$(run_tick ARCHIVE_CAPACITY_MB=100 STUB_VERIFY=fail)
echo "$out"
check "base nova recusada pelo pg_verifybackup não entra nem custa nenhuma base antiga quando cabe no PVC" '[ "$(ls "$root/111/base")" = "'"$before"'" ]'
check "a base recusada não sobra no arquivo" '[ -z "$(ls -A "$root/111/base" | grep "^\.partial")" ]'

new_root no-room
mk_base "$root/111/base" "$(stamp '3 days')" 1024
kept=$(stamp '2 days')
mk_base "$root/111/base" "$kept" 1024
out=$(run_tick ARCHIVE_CAPACITY_MB=2 STUB_VERIFY=fail)
echo "$out"
check "sem espaço para duas bases, descarta a mais antiga" '[ "$(ls "$root/111/base")" = "$kept" ]'
check "a base nova que falha com uma só restando registra ERRO" 'grep -q "ERRO base nova falhou" <<<"$out"'

new_root happy
oldest=$(stamp '3 days')
mk_base "$root/111/base" "$oldest" 1024
mk_base "$root/111/base" "$(stamp '2 days')" 1024
touch "$root/111/wal/000000010000000000000002.gz"
out=$(run_tick ARCHIVE_CAPACITY_MB=200 RM_CALLS="$work/calls-rm")
echo "$out"
check "base verificada entra e a mais antiga sai" '[ "$(ls "$root/111/base" | wc -l)" -eq 2 ] && [ ! -d "$root/111/base/$oldest" ]'
check "do WAL sai só o segmento anterior ao início da base mais antiga que fica" '[ "$(ls "$root/111/wal" | tr "\n" " ")" = "000000010000000000000003.gz 000000010000000000000004.gz " ]'
check "a base mais antiga perde o nome final antes de ser apagada" 'grep -q "^\.partial-.*$oldest" "$work/calls-rm" && ! grep -qx "$oldest" "$work/calls-rm"'

new_root idle
mk_base "$root/111/base" "$(stamp '1 hour')" 1024
out=$(run_tick ARCHIVE_CAPACITY_MB=100 CALLS="$work/calls-first")
check "a primeira rodada consulta o banco" 'grep -q psql "$work/calls-first"'
out=$(run_tick ARCHIVE_CAPACITY_MB=100 WALCTL_ROUND=1 CALLS="$work/calls-idle")
check "rodada sem base devida nem manutenção não executa nenhum cliente do Postgres" '[ ! -s "$work/calls-idle" ]'
out=$(run_tick ARCHIVE_CAPACITY_MB=100 WALCTL_ROUND=10 CALLS="$work/calls-full")
check "a cada 10 rodadas consulta o banco de novo" 'grep -q psql "$work/calls-full"'

new_root future
mk_base "$root/111/base" "$(stamp '-10 days')" 1024
out=$(run_tick ARCHIVE_CAPACITY_MB=100)
check "base com carimbo no futuro registra ERRO" 'grep -q "ERRO base .* está no futuro" <<<"$out"'
new_root near-future
mk_base "$root/111/base" "$(stamp '-200 seconds')" 1024
out=$(run_tick ARCHIVE_CAPACITY_MB=100)
check "um salto dentro da margem de 300 s não registra ERRO" '! grep -q ERRO <<<"$out"'

new_root renewed
mk_base "$root/111/base" "$(stamp '1 hour')" 1024
echo 222 >"$work/state.sysid"
out=$(run_tick ARCHIVE_CAPACITY_MB=100 WALCTL_ROUND=10)
check "identificador novo na consulta periódica troca o cache" '[ "$(cat "$work/state.sysid")" = 111 ]'
echo 222 >"$work/state.sysid"
touch -d '3 days ago' "$root/111/base/$(ls "$root/111/base")"
out=$(run_tick ARCHIVE_CAPACITY_MB=100 WALCTL_ROUND=1 STUB_SYSID=333)
check "base devida com identificador diferente do cache não é gravada no diretório antigo" '[ "$(ls "$root/111/base" | wc -l)" -eq 1 ] && [ ! -e "$work/state.sysid" ]'

new_root stop
env PATH="$work/bin:$PATH" ARCHIVE_ROOT="$root" WAL_SCRIPTS="$comp" WALCTL_STATE="$work/state" STUB_BASE_WAIT="$work/base-started" \
  sh "$comp/walctl.sh" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 1 100); do
  [ -e "$work/base-started" ] && break
  sleep 0.1
done
kill -TERM "$pid"
for _ in $(seq 1 50); do
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
done
check "SIGTERM no meio do base backup encerra o arquivador em 5 s" '[ -e "$work/base-started" ] && ! kill -0 "$pid" 2>/dev/null'
kill -9 "$pid" 2>/dev/null || true

exit "$fails"
