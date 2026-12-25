#!/usr/bin/env bash
set -euo pipefail

image="${1:?uso: stop-in-time.sh <imagem do postgres>}"
root=$(cd "$(dirname "$0")/../.." && pwd)
scripts="$root/k8s/components/wal-archive"
limit="${STOP_LIMIT_S:-15}"
name="pitr-stop-$$"

cleanup() {
  docker rm -fv "$name-wal" "$name-pg" >/dev/null 2>&1 || true
  docker volume rm "$name-run" "$name-archive" >/dev/null 2>&1 || true
}
trap cleanup EXIT

wait_for() {
  local what=$1
  shift
  for _ in $(seq 1 600); do
    "$@" && return 0
    sleep 0.1
  done
  echo "$what não aconteceu em 60 s" >&2
  docker logs "$name-wal" >&2 || true
  exit 1
}
pg_ready() { docker exec "$name-pg" pg_isready -q -h 127.0.0.1 -U postgres; }
base_running() { grep -q 'pg_basebackup --max-rate=256k -D' <<<"$(docker top "$name-wal" 2>/dev/null)"; }

docker volume create "$name-run" >/dev/null
docker volume create "$name-archive" >/dev/null
docker run --rm -u 0 --entrypoint chown -v "$name-run:/run-pg" -v "$name-archive:/wal-archive" "$image" 999:999 /run-pg /wal-archive

docker run -d --name "$name-pg" --cpus 0.75 -e POSTGRES_HOST_AUTH_METHOD=trust \
  -v "$name-run:/var/run/postgresql" -v "$name-archive:/wal-archive" -v "$scripts:/wal-scripts:ro" \
  "$image" postgres -c archive_mode=on -c "archive_command=sh /wal-scripts/archive.sh %p %f" >/dev/null
wait_for "o Postgres pronto" pg_ready
docker run -d --name "$name-wal" --cpus 0.25 --memory 128m --network "container:$name-pg" \
  -e PGHOST=/var/run/postgresql -e PGUSER=postgres -e PGDATABASE=postgres \
  -v "$name-run:/var/run/postgresql" -v "$name-archive:/wal-archive" -v "$scripts:/wal-scripts:ro" \
  --entrypoint sh "$image" -c 'mkdir /tmp/slow && printf "#!/bin/sh\nexec %s --max-rate=256k \"\$@\"\n" "$(command -v pg_basebackup)" >/tmp/slow/pg_basebackup &&
    chmod +x /tmp/slow/pg_basebackup && PATH=/tmp/slow:$PATH exec sh /wal-scripts/walctl.sh' >/dev/null
wait_for "o primeiro base backup" base_running

start=$(date +%s%N)
stop_one() {
  docker stop -t 30 "$name-$1" >/dev/null
  echo "$((($(date +%s%N) - start) / 1000000)) $(docker inspect -f '{{.State.ExitCode}}' "$name-$1")"
}
exec 3< <(stop_one pg) 4< <(stop_one wal)
read -r pg_ms pg_code <&3
read -r wal_ms wal_code <&4

echo "parada durante o primeiro base backup: postgres em $pg_ms ms (saída $pg_code), wal-archiver em $wal_ms ms (saída $wal_code), limite $limit s"
failed=0
if grep -q ' base .* verificada, [0-9]* KiB' <<<"$(docker logs "$name-wal" 2>&1)"; then
  echo "o base backup terminou antes de o contêiner parar; a parada no meio dele não foi testada" >&2
  failed=1
fi
for result in "postgres $pg_ms $pg_code" "wal-archiver $wal_ms $wal_code"; do
  read -r who ms code <<<"$result"
  if [ "$code" -eq 137 ] || [ "$ms" -gt $((limit * 1000)) ]; then
    echo "o $who não parou sozinho em $limit s" >&2
    failed=1
  fi
done
exit "$failed"
