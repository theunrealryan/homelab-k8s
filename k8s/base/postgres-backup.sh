#!/bin/sh
set -eu

keep="${KEEP:-30}"
out="/backups/tasks-$(date -u +%Y%m%dT%H%M%SZ).dump"
partial_stale_min=16
PGDATA=""
snap_pid=""
child=""

cleanup() {
  status=$?
  if [ -n "$snap_pid" ]; then
    exec 3>&- || true
    kill "$snap_pid" 2>/dev/null || true
  fi
  if [ -n "$PGDATA" ] && [ -d "$PGDATA" ]; then
    if [ "$status" -ne 0 ] && [ -f /tmp/pg.log ]; then
      cat /tmp/pg.log >&2
    fi
    pg_ctl --wait --mode=immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
  if [ -n "$child" ]; then
    kill "$child" 2>/dev/null || true
  fi
  rm -f "$out.partial" /tmp/snap.in /tmp/snap.out
}
trap cleanup EXIT
trap 'exit 143' TERM

find /backups -maxdepth 1 -type f -name 'tasks-*.dump.partial' -mmin "+$partial_stale_min" -print -delete || true

run() {
  "$@" &
  child=$!
  if wait "$child"; then
    child=""
  else
    status=$?
    child=""
    return "$status"
  fi
}

wait_limit="${WAIT_SECONDS:-600}"
wait_start=$(date +%s)
until pg_isready --quiet; do
  if [ "$(($(date +%s) - wait_start))" -ge "$wait_limit" ]; then
    echo "postgres não respondeu em ${wait_limit} s" >&2
    exit 1
  fi
  sleep 1
done
echo "postgres pronto após $(($(date +%s) - wait_start)) s"

rm -f /tmp/snap.in /tmp/snap.out
mkfifo /tmp/snap.in
psql -XAtq -v ON_ERROR_STOP=1 </tmp/snap.in >/tmp/snap.out &
snap_pid=$!
exec 3>/tmp/snap.in
printf '%s\n' 'BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;' 'SELECT pg_export_snapshot();' 'SELECT count(*) FROM tasks;' >&3
tries=0
until [ "$(wc -l </tmp/snap.out)" -ge 2 ]; do
  tries=$((tries + 1))
  if [ "$tries" -ge 50 ] || ! kill -0 "$snap_pid" 2>/dev/null; then
    echo "não foi possível exportar o snapshot" >&2
    exit 1
  fi
  sleep 0.2
done
snapshot=$(sed -n 1p /tmp/snap.out)
source_rows=$(sed -n 2p /tmp/snap.out)
run pg_dump --format=custom --snapshot="$snapshot" --file="$out.partial"
printf '%s\n' 'COMMIT;' >&3
exec 3>&-
wait "$snap_pid"
snap_pid=""

PGDATA=$(mktemp -d /tmp/verify.XXXXXX)
export PGDATA
initdb --username=postgres --auth=trust >/dev/null
pg_ctl --wait --log=/tmp/pg.log \
  --options="-k /tmp -c listen_addresses='' -c shared_buffers=32MB -c max_connections=10 -c fsync=off -c autovacuum=off" \
  start >/dev/null
createdb --host=/tmp --username=postgres verify
run pg_restore --host=/tmp --username=postgres --dbname=verify --exit-on-error --no-owner --no-acl "$out.partial"
rows=$(psql --host=/tmp --username=postgres --dbname=verify -XAtq -c 'SELECT count(*) FROM tasks')
pg_ctl --wait --mode=fast stop >/dev/null
rm -rf "$PGDATA"
PGDATA=""

if [ "$rows" != "$source_rows" ]; then
  echo "restore com $rows tarefas, o snapshot do dump tem $source_rows" >&2
  exit 1
fi

mv "$out.partial" "$out"
echo "backup $out $(wc -c <"$out") bytes, restore verified, tasks=$rows source=$source_rows snapshot=$snapshot"
ls -1r /backups/tasks-*.dump | tail -n +"$((keep + 1))" | xargs -r rm -f --
