#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio para todos os containers do cluster e só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
limit="${REBOOT_LIMIT_S:-240}"
offline_settle="${REBOOT_OFFLINE_SETTLE_S:-480}"
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
cut=0
failed=0

addresses() {
  docker ps -a --filter label=k3d.cluster=homelab --format '{{.Names}}' | xargs docker inspect \
    --format '{{.Name}} {{(index .NetworkSettings.Networks "k3d-homelab").IPAddress}}' | sed 's|^/||' | sort
}

ready_nodes() {
  kubectl get nodes --context "$ctx" --request-timeout=5s --no-headers \
    -o custom-columns='READY:.status.conditions[?(@.type=="Ready")].status' 2>/dev/null | grep -c '^True' || true
}

ready_code() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert "$work/ca.crt" --resolve "$1:8443:127.0.0.1" "https://$1:8443/ready" || true
}

outbound_rule() {
  sudo iptables -w "$1" DOCKER-USER -s "$subnet" ! -d "$subnet" -m comment --comment reboot-test -j REJECT
}

internet() {
  docker exec k3d-homelab-agent-0 sh -c 'wget -q -T 5 -O /dev/null http://example.com'
}

cleanup() {
  if [ "$cut" = 1 ]; then outbound_rule -D || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

restart_all() {
  local settle="$3" name stopped start nodes prod dev rc served took lost restarts
  echo "== $1: docker $2 em tudo e subida na ordem inversa dos IPs: ${order[*]}"
  docker "$2" "${order[@]}" >/dev/null
  stopped=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  start=$SECONDS
  for name in "${order[@]}"; do
    docker start "$name" >/dev/null || failed=1
  done

  nodes=0 prod="" dev="" rc=1 served=""
  while [ $((SECONDS - start)) -lt "$settle" ]; do
    nodes=$(ready_nodes)
    prod=$(ready_code tasks.localhost)
    dev=$(ready_code tasks.dev.localhost)
    if [ -z "$served" ] && [ "$nodes $prod $dev" = "3 200 200" ]; then served=$((SECONDS - start)); fi
    if [ "${served:-$((SECONDS - start))}" -ge "$limit" ]; then break; fi
    rc=0
    timeout 60 bash "$repo/scripts/post-reboot.sh" "$ctx" >"$work/post-reboot" 2>&1 || rc=$?
    if [ "$nodes $prod $dev $rc" = "3 200 200 0" ]; then break; fi
    sleep 5
  done
  took=$((SECONDS - start))

  addresses >"$work/after"
  echo "== IP de cada container depois de subir"
  cat "$work/after"
  if diff "$work/before" "$work/after"; then
    echo "ok: cada container voltou com o mesmo IP"
  else
    echo "FALHOU: o IP mudou com a ordem de subida" >&2
    failed=1
  fi

  for name in "${order[@]}"; do
    [ "$name" != k3d-homelab-serverlb ] || continue
    docker logs --since "$stopped" "$name" >"$work/log" 2>&1
    lost=$(grep -c 'failed to find interface' "$work/log" || true)
    restarts=$(docker inspect "$name" --format '{{.RestartCount}}')
    if [ "$lost" -eq 0 ]; then
      echo "ok: $name sem 'failed to find interface' (reinícios: $restarts)"
    else
      echo "FALHOU: $name com $lost linhas de 'failed to find interface' (reinícios: $restarts)" >&2
      failed=1
    fi
  done

  if [ "$nodes $prod $dev $rc" = "3 200 200 0" ] && [ "$served" -lt "$limit" ]; then
    echo "ok: $1: 3 nós Ready e /ready 200 no prod e no dev em $served s, post-reboot.sh com 0 em $took s"
  else
    echo "FALHOU: $1, em $took s (3 nós Ready e /ready 200 em: ${served:-nunca}): $nodes nós Ready, /ready $prod no prod e $dev no dev, post-reboot.sh saiu com $rc:" >&2
    cat "$work/post-reboot" >&2
    failed=1
  fi
}

subnet=$(docker network inspect k3d-homelab -f '{{(index .IPAM.Config 0).Subnet}}')
kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"
addresses >"$work/before"
echo "== IP de cada container antes de parar"
cat "$work/before"
mapfile -t order < <(sort -t. -k4,4nr "$work/before" | cut -d' ' -f1)
if [ "${#order[@]}" -ne 4 ]; then
  echo "FALHOU: esperado 3 nós e o load balancer, vieram ${#order[@]} containers" >&2
  exit 1
fi

restart_all "com internet" stop "$limit"
[ "$failed" -eq 0 ]

internet
outbound_rule -I
cut=1
if internet; then
  echo "FALHOU: o nó ainda alcança a internet depois do corte" >&2
  exit 1
fi
restart_all "sem internet" kill "$offline_settle"
if internet; then
  echo "FALHOU: o corte da internet não durou até o fim" >&2
  failed=1
fi
outbound_rule -D
cut=0
internet

exit "$failed"
