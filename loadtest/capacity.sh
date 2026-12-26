#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

usage='uso: capacity.sh <pasta de saída> <repetições> <réplicas/operação/req por s>...
réplicas: 1, 2 ou 1cpu (uma réplica limitada a 1 CPU)
operação: empty, page, page100 ou create
exemplo: capacity.sh /tmp/capacidade 5 1/page/250 1/page/300 2/page/300'
[[ $# -ge 3 && $2 =~ ^[1-9][0-9]*$ ]] || { echo "$usage" >&2; exit 2; }
folder=$1
reps=$2
shift 2
steps=("$@")
for s in "${steps[@]}"; do
  [[ $s =~ ^(1|2|1cpu)/(empty|page|page100|create)/[1-9][0-9]*$ ]] || { echo "passo inválido: $s" >&2; echo "$usage" >&2; exit 2; }
done
mkdir -p "$folder"
out=$(cd "$folder" && pwd)
seconds="${SECONDS_PER_STEP:-60}"
rows="${ROWS:-10000}"
guard="${GUARD_URL:-}"
[ ! -e "$out/steps.csv" ] || { echo "$out já tem resultado" >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."

registry=ghcr.io/theunrealryan/homelab-k8s
postgres=$(grep -oE "$registry/postgres:[^[:space:]]+@sha256:[0-9a-f]{64}" k8s/base/postgres-statefulset.yaml)
api=$registry/tasks-api@$(grep -A 3 "name: .*tasks-api" k8s/overlays/prod/kustomization.yaml | grep -oE 'sha256:[0-9a-f]{64}')
printf '%s\n' "$postgres" "$api" "$(k6 version)" | tee "$out/versions.txt"

id=cap-$$
load=
cleanup() {
  [ -z "$load" ] || kill "$load" 2>/dev/null || true
  docker rm -f "$id-1" "$id-2" "$id-1cpu" "$id-pg" >/dev/null 2>&1 || true
  docker volume rm "$id-data" >/dev/null 2>&1 || true
  docker network rm "$id" >/dev/null 2>&1 || true
}
trap cleanup EXIT

db=(-e "PGHOST=$id-pg" -e PGUSER=tasks -e PGDATABASE=tasks)
docker network create "$id" >/dev/null
docker run -d --name "$id-pg" --network "$id" --memory 512m -v "$id-data:/var/lib/postgresql" \
  -e POSTGRES_USER=tasks -e POSTGRES_DB=tasks -e POSTGRES_HOST_AUTH_METHOD=trust "$postgres" >/dev/null
for _ in $(seq 1 60); do
  docker exec "$id-pg" pg_isready -q -h 127.0.0.1 -U tasks -d tasks && break
  sleep 1
done
docker run --rm --network "$id" "${db[@]}" "$api" python -m tasks_api.migrate
docker exec "$id-pg" psql -q -v ON_ERROR_STOP=1 -U tasks -d tasks \
  -c "INSERT INTO tasks (title) SELECT rpad('tarefa ' || g, 60, 'x') FROM generate_series(1, $rows) g" \
  -c "VACUUM ANALYZE tasks"

start_api() {
  local name=$1 port=$2
  shift 2
  docker run -d --name "$id-$name" --network "$id" --memory 384m "$@" -p "127.0.0.1:$port:5000" \
    "${db[@]}" -e GUNICORN_CMD_ARGS="--graceful-timeout 20 --keep-alive 95" "$api" >/dev/null
  curl -fsS --retry 30 --retry-delay 1 --retry-all-errors "http://127.0.0.1:$port/ready" 2>/dev/null ||
    { echo "a réplica $name não ficou pronta" >&2; exit 1; }
}
start_api 1 18081
start_api 2 18082
start_api 1cpu 18083 --cpus 1

cpu_usec() {
  local name total=0 used
  for name in "$@"; do
    used=$(docker exec "$id-$name" sh -c 'sed -n "s/^usage_usec //p" /sys/fs/cgroup/cpu.stat')
    total=$((total + used))
  done
  echo "$total"
}

guard_ok() {
  [ -z "$guard" ] || [ "$(curl -sk --max-time 1 -o /dev/null -w '%{http_code}' "$guard")" = 200 ]
}

step() {
  local rep=$1 replicas op rate apis bases misses=0 api_before pg_before api_after pg_after
  IFS=/ read -r replicas op rate <<<"$2"
  case $replicas in
    1) apis=(1) bases=http://127.0.0.1:18081 ;;
    2) apis=(1 2) bases=http://127.0.0.1:18081,http://127.0.0.1:18082 ;;
    1cpu) apis=(1cpu) bases=http://127.0.0.1:18083 ;;
  esac
  api_before=$(cpu_usec "${apis[@]}")
  pg_before=$(cpu_usec pg)
  k6 run --quiet --address 127.0.0.1:0 -e OP="$op" -e RATE="$rate" -e SECONDS="$seconds" -e BASES="$bases" \
    loadtest/capacity.js >"$out/k6.txt" 2>>"$out/k6.err" &
  load=$!
  while kill -0 "$load" 2>/dev/null; do
    if guard_ok; then misses=0; else misses=$((misses + 1)); fi
    [ "$misses" -lt 2 ] || { echo "abortado em $2: $guard não respondeu 200 duas vezes seguidas" >&2; exit 3; }
    [ ! -e "$out/stop" ] || { echo "abortado em $2: achei $out/stop" >&2; exit 3; }
    sleep 3
  done
  wait "$load" || { echo "o k6 falhou em $2; veja $out/k6.err" >&2; exit 1; }
  load=
  api_after=$(cpu_usec "${apis[@]}")
  pg_after=$(cpu_usec pg)
  echo "$rep,$replicas,$op,$rate,$seconds,$(cat "$out/k6.txt"),$((api_after - api_before)),$((pg_after - pg_before))" |
    tee -a "$out/steps.csv"
  sleep 10
}

echo "rep,replicas,op,rate,seconds,requests,dropped,failed,med_ms,p95_ms,p99_ms,api_cpu_us,pg_cpu_us" | tee "$out/steps.csv"
for replicas in 1 2 1cpu; do step aquecimento "$replicas/page/50"; done
for rep in $(seq 1 "$reps"); do
  for i in "${!steps[@]}"; do
    step "$rep" "${steps[$(((i + rep - 1) % ${#steps[@]}))]}"
  done
done
