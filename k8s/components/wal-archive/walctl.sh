#!/bin/sh
set -u
. "${WAL_SCRIPTS:-/wal-scripts}/lib.sh"

root=${ARCHIVE_ROOT:-/wal-archive}
interval=$((${BASE_INTERVAL_HOURS:-24} * 3600))
keep=${BASE_KEEP:-2}
budget_kb=$((${ARCHIVE_BUDGET_MB:-1536} * 1024))
state=${WALCTL_STATE:-/tmp/walctl}
stop=0
trap 'stop=1' TERM INT

log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

oldest_base() {
  ls -1 "$base" | head -n 1
}

trim_wal() {
  oldest=$(oldest_base)
  [ -n "$oldest" ] || return 0
  seg=$(sed -n 's/^START WAL LOCATION: .*(file \([0-9A-F]\{24\}\))$/\1/p' "$base/$oldest/backup_label")
  [ -n "$seg" ] || return 0
  ls -1 "$wal" | awk -v seg="$seg" 'length($0) >= 27 && (substr($0, 1, 24) "") < (seg "") { print }' | while read -r f; do
    rm -f -- "$wal/$f"
  done
}

drop_oldest_base() {
  rm -rf -- "${base:?}/$(oldest_base)"
}

used_kb() {
  du -sk "$root" | cut -f1
}

take_base() {
  tmp=$base/.partial-$$
  rm -rf "$tmp"
  log "base backup iniciado"
  if ! pg_basebackup -D "$tmp" -Fp -Xs -c fast; then
    log "pg_basebackup falhou"
    rm -rf "$tmp"
    return 1
  fi
  if ! pg_verifybackup "$tmp"; then
    log "pg_verifybackup recusou a base; descartada"
    rm -rf "$tmp"
    return 1
  fi
  stamp=$(stamp_now)
  if ! mv -T "$tmp" "$base/$stamp"; then
    log "não foi possível dar o nome final à base"
    rm -rf "$tmp"
    return 1
  fi
  sync "$base"
  log "base $stamp verificada, $(du -sk "$base/$stamp" | cut -f1) KiB"
}

prune() {
  n=$(ls -1 "$base" | wc -l)
  while [ "$n" -gt "$keep" ]; do
    drop_oldest_base
    n=$((n - 1))
  done
  trim_wal
  find "$wal" -name '.*.tmp' -mmin +60 -delete
  for d in "$root"/*; do
    [ -d "$d" ] && [ "$d" != "$root/$sysid" ] || continue
    if [ -z "$(find "$d" -type f -mtime -7 | head -n 1)" ]; then
      rm -rf -- "$d"
    fi
  done
  while [ "$(used_kb)" -gt "$budget_kb" ] && [ "$n" -gt 1 ]; do
    log "arquivo acima do orçamento de $((budget_kb / 1024)) MiB: descartando a base mais antiga"
    drop_oldest_base
    n=$((n - 1))
    trim_wal
  done
  if [ "$(used_kb)" -gt "$budget_kb" ]; then
    log "ERRO arquivo acima do orçamento com uma base só; nova base na próxima rodada"
    touch "$state.force"
  fi
}

check_archiver() {
  stuck=$(psql -XAtq -c "select coalesce(last_failed_time > coalesce(last_archived_time, '-infinity'), false) from pg_stat_archiver")
  if [ "$stuck" = t ]; then
    log "ERRO archive_command está falhando: o pg_wal do banco cresce até ele voltar"
  fi
}

make_room() {
  n=$(ls -1 "$base" | wc -l)
  size=$(du -sk "$base/$(ls -1 "$base" | tail -n 1)" | cut -f1)
  while [ "$n" -gt 1 ] && [ $(($(used_kb) + size)) -gt "$budget_kb" ]; do
    log "sem espaço para uma base nova: descartando a base mais antiga"
    drop_oldest_base
    n=$((n - 1))
    trim_wal
  done
}

tick() {
  pg_isready -q -h 127.0.0.1 || return 0
  sysid=$(psql -XAtq -c 'select system_identifier from pg_control_system()') || return 1
  base=$root/$sysid/base
  wal=$root/$sysid/wal
  mkdir -p "$base" "$wal"
  find "$base" -maxdepth 1 -name '.partial-*' -exec rm -rf {} +
  check_archiver
  newest=$(ls -1 "$base" | tail -n 1)
  now=$(date -u +%s)
  retry_after=$(cat "$state.retry" 2>/dev/null || echo 0)
  due=0
  if [ -z "$newest" ]; then
    due=1
  else
    case $newest in
      [0-9]*Z) ;;
      *) log "ERRO nome inesperado em $base: $newest"; return 1 ;;
    esac
    age=$((now - $(stamp_epoch "$newest")))
    if [ "$age" -ge "$interval" ]; then
      due=1
    elif [ -e "$state.force" ] && [ "$age" -ge 3600 ]; then
      due=1
    fi
  fi
  if [ "$due" = 1 ] && [ "$now" -ge "$retry_after" ]; then
    [ -z "$newest" ] || make_room
    if take_base; then
      rm -f "$state.force" "$state.retry"
    else
      echo $((now + 900)) >"$state.retry"
    fi
  fi
  prune
}

log "arquivador iniciado: base a cada ${BASE_INTERVAL_HOURS:-24} h, ${keep} bases, orçamento de $((budget_kb / 1024)) MiB"
while [ "$stop" = 0 ]; do
  (tick) || log "rodada falhou"
  [ -z "${WALCTL_ONCE:-}" ] || break
  sleep 60 &
  wait $!
done
