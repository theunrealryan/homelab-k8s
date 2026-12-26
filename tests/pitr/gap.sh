#!/usr/bin/env bash
set -euo pipefail

image="${1:?uso: gap.sh <imagem do postgres>}"
export MSYS_NO_PATHCONV=1
comp=$(cd "$(dirname "$0")/../../k8s/components/wal-archive" && { pwd -W 2>/dev/null || pwd; })
name="pitr-gap-$$"
fails=0

cleanup() {
  docker rm -fv "$name" "$name-recover" >/dev/null 2>&1 || true
  docker volume rm "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT

q() { docker exec "$name" psql -h 127.0.0.1 -U postgres -XAtqc "$1"; }
in_archive() { docker exec "$name" sh -c "set -eu; cd /wal-archive/$sysid/wal; $1"; }

docker volume create "$name" >/dev/null
docker run --rm -u 0 --entrypoint chown -v "$name:/wal-archive" "$image" 999:999 /wal-archive
docker run -d --name "$name" -e POSTGRES_HOST_AUTH_METHOD=trust -v "$name:/wal-archive" -v "$comp:/wal-scripts:ro" "$image" \
  postgres -c autovacuum=off -c archive_mode=on -c 'archive_command=sh /wal-scripts/archive.sh %p %f' >/dev/null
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
  docker rm -fv "$name-recover" >/dev/null 2>&1 || true
  docker run -d --name "$name-recover" --network none -v "$name:/wal-archive" -v "$comp:/wal-scripts:ro" --tmpfs /restore:uid=999,gid=999 \
    -e SYSID="$sysid" -e TARGET="$target" -e TARGET_EPOCH="$epoch" -e ALLOW_GAP="${allow:-}" -e CLOCK_MARGIN_S="${margin-2}" -e PGHOST=/tmp -e PGUSER=postgres -e PGDATABASE=postgres \
    --entrypoint sh "$image" -c "${2:-exec sh /wal-scripts/recover.sh}" >/dev/null
  for _ in $(seq 1 120); do
    if docker exec "$name-recover" sh -c 'test -f /tmp/ready' 2>/dev/null; then
      if [ -z "$(docker exec "$name-recover" psql -XAtqc "select to_regclass('t')")" ]; then
        result="pronto com a base"
      else
        result="pronto com $(docker exec "$name-recover" psql -XAtqc 'select count(*) from t') linhas"
      fi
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
says() {
  if grep -qE "$1" < <(docker logs "$name-recover" 2>&1); then echo "ok    $2"; else echo "FAIL  $2"; fails=$((fails + 1)); fi
}

recover latest
verdict "arquivo inteiro, latest" "pronto com 300 linhas"
recover "${instants[0]}"
verdict "arquivo inteiro, instante no passado" "pronto com 100 linhas"

good=$(in_archive "ls ../base")
in_archive "cp -a ../base/$good ../base/29990101T000000Z; dd if=/dev/zero of=../base/29990101T000000Z/pg_xact/0000 bs=1 count=60 conv=notrunc 2>/dev/null"
recover latest
verdict "base mais nova corrompida depois de aceita, latest" "pronto com 300 linhas"
says "AVISO: base 29990101T000000Z recusada" "o aviso diz qual base foi recusada"
says "^base $good\$" "a recuperação usa a base anterior"
in_archive "chmod 000 ../base/29990101T000000Z/pg_xact/0000"
recover latest
verdict "base mais nova ilegível, latest" "pronto com 300 linhas"
in_archive "mv ../base/$good /wal-archive/good"
recover latest
verdict "única base corrompida" "saiu com 1"
says "passou no pg_verifybackup" "a mensagem diz que nenhuma base serve"
in_archive "mv /wal-archive/good ../base/$good; rm -r ../base/29990101T000000Z"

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
says "lacuna.*${segments[1]:8}.*ALLOW_GAP=1" "a mensagem diz qual segmento falta e como seguir"
allow=1 recover latest
verdict "segmento do meio ausente, latest com ALLOW_GAP=1" "pronto com 100 linhas"
says "AVISO.*lacuna.*${segments[1]:8}" "o aviso diz qual segmento falta"
recover "${instants[2]}"
verdict "instante depois da lacuna" "saiu com 1"
in_archive "mv /tmp/middle.gz ${segments[1]}.gz"

in_archive "mv ${segments[0]}.gz /tmp/first.gz"
recover latest
verdict "lacuna logo depois da base, latest" "saiu com 1"
says "lacuna.*${segments[0]:8}.*nenhum depois da base" "sem commit depois da base, a mensagem diz isso"
allow=1 recover latest
verdict "lacuna logo depois da base, latest com ALLOW_GAP=1" "pronto com a base"
in_archive "mv /tmp/first.gz ${segments[0]}.gz"

recover "${instants[0]}"
docker exec "$name-recover" sh -c 'set -eu
psql -XAtqc "insert into t select generate_series(1, 50)"
segment=$(psql -XAtqc "select pg_walfile_name(pg_current_wal_insert_lsn())")
psql -XAtqc "select pg_switch_wal()" >/dev/null
for f in 00000002.history "$segment"; do gzip -c "/restore/data/pg_wal/$f" >"/wal-archive/$SYSID/wal/$f.gz"; done'
recover latest
verdict "segmentos de uma timeline abandonada não são lacuna" "pronto com 150 linhas"
in_archive "ls 00000002*; rm 00000002*"

docker exec "$name" sh -c "set -eu; . /wal-scripts/lib.sh; cd /wal-archive/$sysid/base; mv 2* \$(date -u -d @$((${instants[0]#*|} - 600)) +%Y%m%dT%H%M%SZ)
pg_basebackup -U postgres -D .partial -Fp -Xs -c fast; mv .partial \$(date -u -d @$((${instants[0]#*|} - 135)) +%Y%m%dT%H%M%SZ)"
q "insert into t select generate_series(1, 100)"
last=$(q "select pg_walfile_name(pg_current_wal_insert_lsn())")
q "select pg_switch_wal()" >/dev/null
timeout 60 bash -c "until docker exec $name test -f /wal-archive/$sysid/wal/$last.gz; do sleep 1; done"
recover "${instants[0]}"
verdict "sem margem, base com dados de depois do instante e relógio 135 s atrás" "pronto com 300 linhas"
margin='' recover "${instants[0]}"
verdict "com a margem padrão, vale a base anterior" "pronto com 100 linhas"
docker exec "$name" sh -c "cd /wal-archive/$sysid/base; rm -r \$(ls -1 | head -n 1)"
margin='' recover "${instants[0]}"
verdict "com a margem padrão e sem base anterior" "saiu com 1"
says "CLOCK_MARGIN_S" "a mensagem explica a margem"

[ "$fails" -eq 0 ] || { echo "$fails verificação(ões) falharam" >&2; exit 1; }
echo "todas as verificações passaram"
