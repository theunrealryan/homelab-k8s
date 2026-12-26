#!/bin/sh
set -u
. "${WAL_SCRIPTS:-/wal-scripts}/lib.sh"

root=${ARCHIVE_ROOT:-/wal-archive}
interval=$((${BASE_INTERVAL_HOURS:-24} * 3600))
keep=${BASE_KEEP:-2}
limit_kb=$((${ARCHIVE_CAPACITY_MB:-1536} * 1024))
state=${WALCTL_STATE:-/tmp/walctl}
trap 'exit 0' TERM INT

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
  dropped=$(oldest_base)
  mv -T "$base/$dropped" "$base/.partial-$dropped"
  rm -rf -- "${base:?}/.partial-$dropped"
}

used_kb() {
  du -sk "$root/$sysid" | cut -f1
}

warn_foreign() {
  [ ! -e "$state.foreign" ] || return 0
  touch "$state.foreign"
  for d in "$root"/*; do
    [ -d "$d" ] && [ "${d##*/}" != "$sysid" ] && [ "${d##*/}" != lost+found ] || continue
    log "AVISO arquivo de outro identificador (${d##*/}, $(du -sk "$d" | cut -f1) KiB) mantido e fora do orçamento; apague à mão quando não for mais preciso"
  done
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
  while [ "$(used_kb)" -gt "$limit_kb" ] && [ "$n" -gt 1 ]; do
    log "arquivo acima do orçamento de $((limit_kb / 1024)) MiB: descartando a base mais antiga"
    drop_oldest_base
    n=$((n - 1))
    trim_wal
  done
  if [ "$(used_kb)" -gt "$limit_kb" ]; then
    log "ERRO arquivo acima do orçamento com uma base só; nova base na próxima rodada"
    touch "$state.force"
  fi
}

make_room() {
  n=$(ls -1 "$base" | wc -l)
  size=$(du -sk "$base/$(ls -1 "$base" | tail -n 1)" | cut -f1)
  while [ "$n" -gt 1 ] && [ $(($(used_kb) + size)) -gt "$limit_kb" ]; do
    log "ERRO sem espaço para duas bases e uma nova: base mais antiga descartada antes da nova ser verificada; se a nova falhar só resta uma base"
    drop_oldest_base
    n=$((n - 1))
    trim_wal
  done
}

tick() {
  sysid=
  [ ! -e "$state.sysid" ] || read -r sysid <"$state.sysid"
  first=0
  full=0
  [ -n "$sysid" ] || first=1
  if [ "$first" = 1 ] || [ $((round % 10)) -eq 1 ]; then
    full=1
    pg_isready -q -h 127.0.0.1 || return 0
    row=$(psql -XAtq -c "select system_identifier, coalesce(last_failed_time > coalesce(last_archived_time, '-infinity'), false) from pg_control_system(), pg_stat_archiver") || return 1
    seen=${row%%|*}
    [ -n "$seen" ] || return 1
    if [ "$seen" != "$sysid" ]; then
      first=1
      rm -f "$state.newest" "$state.force" "$state.retry"
    fi
    sysid=$seen
    echo "$sysid" >"$state.sysid"
    if [ "${row##*|}" = t ]; then
      log "ERRO archive_command está falhando: o pg_wal do banco cresce até ele voltar"
    fi
  fi
  base=$root/$sysid/base
  wal=$root/$sysid/wal
  if [ ! -d "$base" ] || [ ! -d "$wal" ]; then
    mkdir -p "$base" "$wal"
  fi
  work=$full
  if [ "$first" = 1 ]; then
    find "$base" -maxdepth 1 -name '.partial-*' -exec rm -rf {} +
    warn_foreign
  fi
  newest=
  for d in "$base"/*; do
    [ -d "$d" ] && newest=${d##*/}
  done
  now=$(date -u +%s)
  retry_after=0
  [ ! -e "$state.retry" ] || read -r retry_after <"$state.retry"
  due=0
  if [ -z "$newest" ]; then
    due=1
  else
    case $newest in
      [0-9]*Z) ;;
      *) log "ERRO nome inesperado em $base: $newest"; return 1 ;;
    esac
    cached_name=
    cached=
    [ ! -e "$state.newest" ] || read -r cached_name cached <"$state.newest"
    if [ "$cached_name" = "$newest" ] && [ -n "$cached" ]; then
      newest_epoch=$cached
    else
      newest_epoch=$(stamp_epoch "$newest")
      echo "$newest $newest_epoch" >"$state.newest"
    fi
    age=$((now - newest_epoch))
    if [ "$full" = 1 ] && [ "$age" -lt -300 ]; then
      log "ERRO base $newest está no futuro: nenhuma base nova até o relógio passar dela"
    fi
    if [ "$age" -ge "$interval" ]; then
      due=1
    elif [ -e "$state.force" ] && [ "$age" -ge 3600 ]; then
      due=1
    fi
  fi
  if [ "$due" = 1 ] && [ "$now" -ge "$retry_after" ]; then
    pg_isready -q -h 127.0.0.1 || return 0
    seen=$(psql -XAtq -c 'select system_identifier from pg_control_system()') || return 1
    if [ "$seen" != "$sysid" ]; then
      rm -f "$state.sysid" "$state.newest" "$state.force" "$state.retry"
      return 0
    fi
    work=1
    [ -z "$newest" ] || make_room
    if take_base; then
      rm -f "$state.force" "$state.retry"
    else
      echo $((now + 900)) >"$state.retry"
      if [ "$(ls -1 "$base" | wc -l)" -le 1 ]; then
        log "ERRO base nova falhou e só resta uma base verificada; nova tentativa em 15 min"
      fi
    fi
  fi
  [ "$work" = 0 ] || prune
}

log "arquivador iniciado: base a cada ${BASE_INTERVAL_HOURS:-24} h, ${keep} bases, orçamento de $((limit_kb / 1024)) MiB"
round=${WALCTL_ROUND:-0}
while :; do
  round=$((round + 1))
  (tick) &
  wait $! || log "rodada falhou"
  [ -z "${WALCTL_ONCE:-}" ] || break
  sleep 60 &
  wait $!
done
