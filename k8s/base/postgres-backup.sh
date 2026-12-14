#!/bin/sh
set -eu

keep="${KEEP:-7}"
out="/backups/tasks-$(date -u +%Y%m%dT%H%M%SZ).dump"
PGDATA=""

cleanup() {
  status=$?
  if [ -n "$PGDATA" ] && [ -d "$PGDATA" ]; then
    if [ "$status" -ne 0 ] && [ -f /tmp/pg.log ]; then
      cat /tmp/pg.log >&2
    fi
    pg_ctl --wait --mode=immediate stop >/dev/null 2>&1 || true
    rm -rf "$PGDATA"
  fi
  rm -f "$out.partial"
}
trap cleanup EXIT

tries=0
until pg_isready --quiet; do
  tries=$((tries + 1))
  if [ "$tries" -ge 30 ]; then
    echo "postgres não respondeu após 30 tentativas" >&2
    exit 1
  fi
  sleep 1
done
echo "postgres pronto após $tries tentativas"

count_source() { psql -XAtq -c 'SELECT count(*) FROM tasks'; }
before=$(count_source)
pg_dump --format=custom --file="$out.partial"
after=$(count_source)

PGDATA=$(mktemp -d /tmp/verify.XXXXXX)
export PGDATA
initdb --username=postgres --auth=trust >/dev/null
pg_ctl --wait --log=/tmp/pg.log \
  --options="-k /tmp -c listen_addresses='' -c shared_buffers=32MB -c max_connections=10 -c fsync=off -c autovacuum=off" \
  start >/dev/null
createdb --host=/tmp --username=postgres verify
pg_restore --host=/tmp --username=postgres --dbname=verify --exit-on-error --no-owner --no-acl "$out.partial"
rows=$(psql --host=/tmp --username=postgres --dbname=verify -XAtq -c 'SELECT count(*) FROM tasks')
pg_ctl --wait --mode=fast stop >/dev/null
rm -rf "$PGDATA"
PGDATA=""

if [ "$before" = "$after" ] && [ "$rows" != "$before" ]; then
  echo "restore com $rows tarefas, a origem tem $before" >&2
  exit 1
fi

mv "$out.partial" "$out"
echo "backup $out $(wc -c <"$out") bytes, restore verified, tasks=$rows source=$before..$after"
ls -1r /backups/tasks-*.dump | tail -n +"$((keep + 1))" | xargs -r rm -f --
