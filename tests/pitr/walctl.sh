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
exit 0
EOS
cat >"$work/bin/psql" <<'EOS'
#!/bin/sh
case "$*" in
  *system_identifier*) echo 111 ;;
  *pg_stat_archiver*) echo f ;;
esac
EOS
cat >"$work/bin/pg_basebackup" <<'EOS'
#!/bin/sh
while [ "$#" -gt 0 ]; do
  case "$1" in -D) dir=$2; shift ;; esac
  shift
done
mkdir -p "$dir"
printf 'START WAL LOCATION: 0/5000028 (file 000000010000000000000005)\n' >"$dir/backup_label"
head -c "$((${STUB_BASE_KB:-1024} * 1024))" /dev/zero >"$dir/data"
EOS
cat >"$work/bin/pg_verifybackup" <<'EOS'
#!/bin/sh
[ "${STUB_VERIFY:-ok}" = ok ]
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

new_root foreign
mk_base "$root/111/base" "$(stamp '2 hours')" 1024
mk_base "$root/111/base" "$(stamp '1 hour')" 1024
mkdir -p "$root/999/wal"
head -c $((6 * 1024 * 1024)) /dev/zero >"$root/999/wal/000000010000000000000009.gz"
touch -d '30 days ago' "$root/999/wal/000000010000000000000009.gz" "$root/999/wal" "$root/999"
out=$(run_tick ARCHIVE_BUDGET_MB=3 ARCHIVE_CAPACITY_MB=100)
echo "$out"
check "o arquivo de outro identificador sem escrita há 30 dias continua lá" '[ -f "$root/999/wal/000000010000000000000009.gz" ]'
check "o arquivo de outro identificador não conta no orçamento do atual: as 2 bases ficam" '[ "$(ls "$root/111/base" | wc -l)" -eq 2 ]'

new_root verify-fails
mk_base "$root/111/base" "$(stamp '3 days')" 1024
mk_base "$root/111/base" "$(stamp '2 days')" 1024
out=$(run_tick ARCHIVE_BUDGET_MB=2 ARCHIVE_CAPACITY_MB=100 STUB_VERIFY=fail)
echo "$out"
check "base nova recusada pelo pg_verifybackup não custa nenhuma base antiga quando cabe no PVC" '[ "$(ls "$root/111/base" | wc -l)" -eq 2 ]'
check "a base recusada não sobra no arquivo" '[ -z "$(ls -A "$root/111/base" | grep "^\.partial")" ]'

new_root no-room
mk_base "$root/111/base" "$(stamp '3 days')" 1024
mk_base "$root/111/base" "$(stamp '2 days')" 1024
out=$(run_tick ARCHIVE_BUDGET_MB=2 ARCHIVE_CAPACITY_MB=2 STUB_VERIFY=fail)
echo "$out"
check "sem espaço para duas bases, descarta a mais antiga" '[ "$(ls "$root/111/base" | wc -l)" -eq 1 ]'
check "a base nova que falha com uma só restando registra ERRO" 'grep -q "ERRO.*só resta uma base" <<<"$out"'

new_root happy
oldest=$(stamp '3 days')
mk_base "$root/111/base" "$oldest" 1024
mk_base "$root/111/base" "$(stamp '2 days')" 1024
out=$(run_tick ARCHIVE_BUDGET_MB=100 ARCHIVE_CAPACITY_MB=200)
echo "$out"
check "base verificada entra e a mais antiga sai" '[ "$(ls "$root/111/base" | wc -l)" -eq 2 ] && [ ! -d "$root/111/base/$oldest" ]'

exit "$fails"
