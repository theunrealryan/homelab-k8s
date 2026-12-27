#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
images=(
  rancher/mirrored-library-traefik:3.6.13@sha256:34d5089d0b414945342848518b383f11f5b3a645504ed87b77ffeb9d683d0e48
  rancher/mirrored-library-traefik:3.8.1@sha256:e7db1d52872c35deece0a5094549bd49ff8f63f940b88b92b9fc6a48a80c729a
)
python=$(grep -m1 -o 'python:[^ ]*@sha256:[0-9a-f]*' "$root/app/Dockerfile")
dial=$(grep -o -- '--serversTransport.forwardingTimeouts.dialTimeout=[0-9a-z]*' "$root/infra/terraform/traefik.tf") ||
  { echo "FALHOU: o traefik.tf não define o dialTimeout; sem ele, cada tentativa num nó morto espera 30 s" >&2; exit 1; }
burst=200
ceiling=28
id="retry-test-$$"
work=$(mktemp -d)
containers=()
failed=0

cleanup() {
  if [ "${#containers[@]}" -gt 0 ]; then docker rm -f "${containers[@]}" >/dev/null 2>&1 || true; fi
  docker network rm "$id" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

start() {
  containers+=("$1")
  docker run -d --name "$@" >/dev/null
}

call() {
  curl -s -o "$work/answer" -w '%{http_code}' --max-time 10 -H "Host: $1" -X "$2" --data "$4" "http://127.0.0.1:$port$3" || true
}

received() {
  docker logs "$id-backend" 2>&1 | grep -cxF "recebido $1" || true
}

refused() {
  local url="http://127.0.0.1:$port/burst-[1-$burst]"
  curl -s -Z --parallel-immediate --parallel-max "$burst" -o /dev/null -w '%{http_code}\n' --max-time 15 -H "Host: $1" -X POST --data junto "$url" |
    grep -vc '^200$' || true
}

gives_up() {
  curl -s -o /dev/null --max-time 0.5 -H "Host: $1" "http://127.0.0.1:$port/desiste-$1" || true
  sleep 3
  docker logs "$id-$tag" 2>&1 | jq -rR --arg path "/desiste-$1" 'fromjson? | select(.RequestPath == $path) | .DownstreamStatus'
}

expect() {
  if [ "$2" = "$3" ]; then
    echo "ok: $1: $2"
  else
    echo "FALHOU: $1: esperado '$3', veio '$2'" >&2
    failed=1
  fi
}

middleware() {
  yq -o json '.spec' "$root/k8s/base/api-$1.yaml"
}

docker network create "$id" >/dev/null
subnet=$(docker network inspect "$id" -f '{{(index .IPAM.Config 0).Subnet}}')
dead="${subnet%.*}.250"
start "$id-backend" --network "$id" -v "$root/tests/ingress/retry_backend.py:/backend.py:ro" "$python" python -I /backend.py 5000

chain=$(yq '.patches[].patch | select(contains("router.middlewares")) | from_yaml | .metadata.annotations["traefik.ingress.kubernetes.io/router.middlewares"]' "$root/k8s/overlays/prod/kustomization.yaml" |
  tr ',' '\n' | sed 's/^tasks-prod-tasks-api-//; s/@kubernetescrd$//' | jq -Rnc '[inputs]')
echo "ordem no prod: $chain; $dial; nó morto em $dead"
[ "$chain" = '["ratelimit","buffering","retry"]' ] || { echo "FALHOU: o prod precisa de ratelimit, buffering e retry, nesta ordem: sem buffering, POST lentos prendem a API, e o retry antes dele manda a segunda tentativa sem corpo" >&2; exit 1; }

jq -n --argjson chain "$chain" --arg dead "http://$dead:5000" --arg alive "http://$id-backend:5000" \
  --argjson ratelimit "$(middleware ratelimit)" --argjson buffering "$(middleware buffering)" --argjson retry "$(middleware retry)" '{
  http: {
    middlewares: {ratelimit: $ratelimit, buffering: $buffering, retry: $retry, retry2: ($retry | .retry.attempts = 2)},
    services: {api: {loadBalancer: {servers: [{url: $dead}, {url: $alive}]}}, dead: {loadBalancer: {servers: [{url: $dead}]}}, alive: {loadBalancer: {servers: [{url: $alive}]}}},
    routers: {
      prod: {rule: "Host(`prod`)", service: "api", middlewares: $chain},
      two: {rule: "Host(`two`)", service: "api", middlewares: ($chain - ["retry"] + ["retry2"])},
      control: {rule: "Host(`control`)", service: "api", middlewares: ($chain - ["retry"])},
      gone: {rule: "Host(`gone`)", service: "dead", middlewares: $chain},
      gonecontrol: {rule: "Host(`gonecontrol`)", service: "dead", middlewares: ($chain - ["retry"])},
      alive: {rule: "Host(`alive`)", service: "alive", middlewares: $chain}
    }
  }
}' >"$work/dynamic.yml"
chmod 755 "$work"

for image in "${images[@]}"; do
  tag="${image#*:}"
  tag="${tag%%@*}"
  echo "== Traefik $tag"
  start "$id-$tag" --network "$id" -p 127.0.0.1::80 -v "$work/dynamic.yml:/dynamic.yml:ro" "$image" \
    --entryPoints.web.address=:80 --providers.file.filename=/dynamic.yml --accesslog=true --accesslog.format=json "$dial"
  port=$(docker port "$id-$tag" 80/tcp | sed 's/.*://')
  for _ in $(seq 1 30); do
    [ "$(call alive GET /up "")" = 200 ] && break
    sleep 1
  done

  codes=""
  for n in $(seq 1 6); do codes+="$(call control POST "/control-$tag" "$n") "; done
  expect "sem o retry, metade dos POST cai no pod morto" "$(tr ' ' '\n' <<<"$codes" | grep -c '^5' || true)" 3

  codes=""
  once=0
  for n in $(seq 1 10); do
    codes+="$(call prod POST "/tasks-$tag" "tarefa $n") "
    if [ "$(cat "$work/answer")" = "tarefa $n" ] && [ "$(received "POST /tasks-$tag tarefa $n")" = 1 ]; then once=$((once + 1)); fi
  done
  expect "com o retry, os POST respondem" "$(tr ' ' '\n' <<<"$codes" | grep -c '^200' || true)" 10
  expect "cada POST chegou uma vez só e com o corpo inteiro" "$once" 10

  two=$(refused two)
  if [ "$two" -gt "$ceiling" ]; then
    echo "ok: com 2 tentativas, $two de $burst POST simultâneos falham, acima do teto de $ceiling"
  else
    echo "FALHOU: com 2 tentativas só $two de $burst POST simultâneos falharam; o teto de $ceiling não distingue 2 de 4" >&2
    failed=1
  fi
  four=$(refused prod)
  if [ "$four" -le "$ceiling" ]; then
    echo "ok: com as tentativas do prod, $four de $burst POST simultâneos falham, dentro do teto de $ceiling"
  else
    echo "FALHOU: com as tentativas do prod, $four de $burst POST simultâneos falharam; o teto é $ceiling" >&2
    failed=1
  fi

  echo "cliente que desiste durante a conexão: o Traefik registra $(gives_up gone) com o retry e $(gives_up gonecontrol) sem ele"

  for method in POST GET; do
    code=$(call alive "$method" "/drop-$tag" enviado)
    expect "$method enviado e sem resposta não é repetido" "$code, recebido $(received "$method /drop-$tag enviado") vez" "502, recebido 1 vez"
  done
done

[ "$failed" -eq 0 ]
