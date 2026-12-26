#!/bin/sh
set -eu
umask 077
. /wal-scripts/lib.sh

root=/wal-archive/${SYSID:?}
target=${TARGET:?}
target_epoch=${TARGET_EPOCH:?}
margin=${CLOCK_MARGIN_S:-300}
pgdata=/restore/data
stop=0
trap 'stop=1' TERM INT

bases=
for d in "$root"/base/*; do
  [ -d "$d" ] || continue
  if [ "$target" = latest ] || [ $(($(stamp_epoch "${d##*/}") + margin)) -le "$target_epoch" ]; then
    bases="${d##*/} $bases"
  fi
done
if [ -z "$bases" ]; then
  echo "nenhuma base verificada em $root termina antes de $target" >&2
  [ "$target" = latest ] || echo "a base precisa terminar $margin s antes do instante, porque um relógio que recuou pode ter carimbado nela dados de depois dele; para mudar, CLOCK_MARGIN_S=<segundos>, e confira os dados recuperados" >&2
  echo "identificadores no arquivo (use SYSID=<identificador>):" >&2
  for d in /wal-archive/*; do
    [ -d "$d" ] || continue
    echo "  ${d##*/}: base mais recente '$(ls -1 "$d/base" 2>/dev/null | tail -n 1)'" >&2
  done
  exit 1
fi

best=
for name in $bases; do
  rm -rf "$pgdata"
  if cp -a "$root/base/$name" "$pgdata" && pg_verifybackup -q "$pgdata"; then
    best=$name
    break
  fi
  echo "AVISO: base $name recusada: a cópia ou o pg_verifybackup falhou" | tee -a /tmp/warnings >&2
done
if [ -z "$best" ]; then
  echo "nenhuma base que serve para $target passou no pg_verifybackup" >&2
  exit 1
fi
echo "base $best"
echo "$best" >/tmp/base

target_conf=
[ "$target" = latest ] || target_conf="recovery_target_time = '$target'"

chmod 0700 "$pgdata"
cat >>"$pgdata/postgresql.conf" <<CONF
listen_addresses = ''
unix_socket_directories = '/tmp'
archive_mode = off
shared_buffers = 32MB
fsync = off
restore_command = 'test -f $root/wal/%f.gz && gzip -dc $root/wal/%f.gz > "%p"'
$target_conf
recovery_target_action = 'promote'
CONF
touch "$pgdata/recovery.signal"
ls -1 "$root/wal" >/tmp/archived

if ! pg_ctl -D "$pgdata" -l /tmp/pg.log -w -t 600 start >/dev/null; then
  tail -n 30 /tmp/pg.log >&2
  exit 1
fi

tries=0
while :; do
  state=$(psql -XAtq -c 'select pg_is_in_recovery()') || {
    tail -n 30 /tmp/pg.log >&2
    exit 1
  }
  [ "$state" = f ] && break
  tries=$((tries + 1))
  if [ "$tries" -ge 1200 ]; then
    echo "a recuperação não terminou em 600 s" >&2
    tail -n 30 /tmp/pg.log >&2
    exit 1
  fi
  sleep 0.5
done
psql -XAtq -c "select coalesce(pg_last_xact_replay_timestamp()::text, 'nenhum depois da base $best')" >/tmp/replayed

if [ "$target" = latest ]; then
  promoted=$(psql -XAtq -c 'select left(pg_walfile_name(pg_current_wal_insert_lsn()), 8)')
  timeline=$(printf '%08X' $((0x$promoted - 1)))
  newest=$(sed -n "s/^$timeline\([0-9A-F]\{16\}\)\.gz$/\1/p" /tmp/archived | sort | tail -n 1)
  applied=$(psql -XAtq -c 'select substr(pg_walfile_name(pg_last_wal_replay_lsn() - 1), 9)')
  if [ "$(printf '%s\n%s\n' "$newest" "$applied" | sort | tail -n 1)" != "$applied" ]; then
    missing=$(psql -XAtq -c "select substr(pg_walfile_name(pg_last_wal_replay_lsn() - 1 + setting::bigint), 9) from pg_settings where name = 'wal_segment_size'")
    gap="lacuna no arquivo: o segmento $missing falta ou está corrompido, e o arquivo vai até $newest. Último commit recuperado: $(cat /tmp/replayed)"
    if [ "${ALLOW_GAP:-}" != 1 ]; then
      echo "$gap. Para ficar só com o que vem antes da lacuna, rode de novo com ALLOW_GAP=1" >&2
      exit 1
    fi
    echo "AVISO: $gap. O que veio depois não está neste banco" | tee -a /tmp/warnings >&2
  fi
fi

touch /tmp/ready
while [ "$stop" = 0 ]; do
  sleep 3600 &
  wait $! || true
done
