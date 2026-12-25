#!/usr/bin/env bash
set -euo pipefail

image="${1:?uso: gap.sh <imagem do postgres>}"
export MSYS_NO_PATHCONV=1
comp=$(cd "$(dirname "$0")/../../k8s/components/wal-archive" && { pwd -W 2>/dev/null || pwd; })
name="pitr-gap-$$"
fails=0

cleanup() {
  docker rm -f "$name" "$name-recover" >/dev/null 2>&1 || true
  docker volume rm "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT

q() { docker exec "$name" psql -h 127.0.0.1 -U postgres -XAtqc "$1"; }
in_archive() { docker exec "$name" sh -c "set -eu; cd /wal-archive/$sysid/wal; $1"; }

docker volume create "$name" >/dev/null
docker run --rm -u 0 --entrypoint chown -v "$name:/wal-archive" "$image" 999:999 /wal-archive
docker run -d --name "$name" -e POSTGRES_HOST_AUTH_METHOD=trust -v "$name:/wal-archive" -v "$comp:/wal-scripts:ro" "$image" \
  postgres -c archive_mode=on -c 'archive_command=sh /wal-scripts/archive.sh %p %f' >/dev/null
timeout 60 bash -c "until docker exec $name pg_isready -q -h 127.0.0.1 -U postgres; do sleep 1; done"

sysid=$(q "select system_identifier from pg_control_system()")
docker exec "$name" sh -c "set -eu; mkdir -p /wal-archive/$sysid/base; pg_basebackup -U postgres -D /wal-archive/$sysid/base/.partial -Fp -Xs -c fast; . /wal-scripts/lib.sh; mv /wal-archive/$sysid/base/.partial /wal-archive/$sysid/base/\$(stamp_now)"
sleep 3
q "create table t (id int)"
segments=()
instants=()
for _ in 1 2 3; do
  q "insert into t select generate_series(1, 100)"
  instants+=("$(q "select to_char(now() at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00|' || extract(epoch from now())::bigint")")
  segments+=("$(q "select pg_walfile_name(pg_current_wal_insert_lsn())")")
  q "select pg_switch_wal()" >/dev/null
done
timeout 60 bash -c "until docker exec $name test -f /wal-archive/$sysid/wal/${segments[2]}.gz; do sleep 1; done"
echo "segmentos: ${segments[*]}"

recover() {
  local target="${1%|*}" epoch=0 state
  [ "$target" = latest ] || epoch="${1#*|}"
  docker rm -f "$name-recover" >/dev/null 2>&1 || true
  docker run -d --name "$name-recover" --network none -v "$name:/wal-archive" -v "$comp:/wal-scripts:ro" --tmpfs /restore:uid=999,gid=999 \
    -e SYSID="$sysid" -e TARGET="$target" -e TARGET_EPOCH="$epoch" -e PGHOST=/tmp -e PGUSER=postgres -e PGDATABASE=postgres \
    --entrypoint sh "$image" -c "${2:-exec sh /wal-scripts/recover.sh}" >/dev/null
  for _ in $(seq 1 120); do
    if docker exec "$name-recover" sh -c 'test -f /tmp/ready' 2>/dev/null; then
      result="pronto com $(docker exec "$name-recover" psql -XAtqc 'select count(*) from t') linhas"
      return
    fi
    state=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$name-recover")
    if [[ $state == exited* ]]; then
      result="saiu com ${state#* }"
      return
    fi
    sleep 1
  done
  result="nem pronto nem encerrado em 120 s"
}

verdict() {
  if [ "$2" = "$result" ]; then echo "ok    $1: $result"; else echo "FAIL  $1: esperado '$2', obtido '$result'"; fails=$((fails + 1)); fi
}
names_gap() {
  if grep -q "lacuna.*${1:8}" < <(docker logs "$name-recover" 2>&1); then echo "ok    $2"; else echo "FAIL  $2"; fails=$((fails + 1)); fi
}

recover latest
verdict "arquivo inteiro, latest" "pronto com 300 linhas"
recover "${instants[0]}"
verdict "arquivo inteiro, instante no passado" "pronto com 100 linhas"

late_segment='mkdir /tmp/bin
printf "#!/bin/sh\ntouch /wal-archive/$SYSID/wal/0000000100000000000000FF.gz\nexec /usr/bin/psql \"\$@\"\n" >/tmp/bin/psql
chmod +x /tmp/bin/psql
PATH=/tmp/bin:$PATH exec sh /wal-scripts/recover.sh'
recover latest "$late_segment"
in_archive "rm 0000000100000000000000FF.gz"
verdict "segmento arquivado depois do início da recuperação não é lacuna" "pronto com 300 linhas"

in_archive "mv ${segments[2]}.gz /tmp/last.gz; head -c 5000 /tmp/last.gz >${segments[2]}.gz"
recover latest
verdict "último segmento truncado, latest" "saiu com 1"
recover "${instants[0]}"
verdict "instante no passado, com lacuna adiante" "pronto com 100 linhas"
in_archive "mv /tmp/last.gz ${segments[2]}.gz"

in_archive "mv ${segments[1]}.gz /tmp/middle.gz; head -c 5000 /tmp/middle.gz >${segments[1]}.gz"
recover latest
verdict "segmento do meio truncado, latest" "saiu com 1"

in_archive "rm ${segments[1]}.gz"
recover latest
verdict "segmento do meio ausente, latest" "saiu com 1"
names_gap "${segments[1]}" "a mensagem diz qual segmento falta"
recover "${instants[2]}"
verdict "instante depois da lacuna" "saiu com 1"

[ "$fails" -eq 0 ] || { echo "$fails verificação(ões) falharam" >&2; exit 1; }
echo "todas as verificações passaram"
