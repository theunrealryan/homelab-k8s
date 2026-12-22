#!/usr/bin/env bash
set -euo pipefail

image="${1:?uso: restart-rpo.sh <imagem do postgres> [overlay]}"
root=$(cd "$(dirname "$0")/../.." && pwd)
overlay="${2:-$root/k8s/overlays/dev}"
limit="${RPO_LIMIT_S:-75}"
name="pitr-restart-rpo-$$"

settings=()
while IFS= read -r arg; do
  case "$arg" in
    archive_command=*) settings+=(-c archive_command=true) ;;
    *=*) settings+=(-c "$arg") ;;
  esac
done < <(kubectl kustomize "$overlay" | yq 'select(.kind == "StatefulSet" and .metadata.name == "postgres") | .spec.template.spec.containers[] | select(.name == "postgres") | .args[]' | tr -d '\r')
[[ " ${settings[*]} " == *" archive_mode=on "* ]] || { echo "o overlay não liga o archive_mode no postgres" >&2; exit 1; }
echo "parâmetros: ${settings[*]}"

cleanup() { docker rm -f "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT

q() { docker exec "$name" psql -U postgres -XAtqc "$1"; }
wait_ready() {
  for _ in $(seq 1 60); do
    docker exec "$name" pg_isready -q -h 127.0.0.1 -U postgres && return 0
    sleep 1
  done
  echo "o Postgres não ficou pronto em 60 s" >&2
  exit 1
}

docker run -d --name "$name" -e POSTGRES_HOST_AUTH_METHOD=trust "$image" postgres "${settings[@]}" >/dev/null
wait_ready
q "create table t (id int)"
docker restart "$name" >/dev/null
wait_ready

q "insert into t values (1)"
segment=$(q "select pg_walfile_name(pg_current_wal_insert_lsn())")
start=$(date +%s)
until [ "$(q "select coalesce(last_archived_wal >= '$segment', false) from pg_stat_archiver")" = t ]; do
  if [ $(($(date +%s) - start)) -ge "$limit" ]; then
    echo "depois de reiniciar o Postgres, o segmento $segment não foi arquivado em $limit s" >&2
    exit 1
  fi
  sleep 1
done
echo "depois de reiniciar o Postgres, a escrita foi arquivada em $(($(date +%s) - start)) s (limite $limit s)"
