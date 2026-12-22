#!/usr/bin/env bash
set -euo pipefail

base="${1:?uso: worker-connections.sh <url-base> <host> [contexto] [container-lb]}"
host="${2:?uso: worker-connections.sh <url-base> <host> [contexto] [container-lb]}"
ctx="${3:-k3d-homelab}"
lb="${4:-k3d-homelab-serverlb}"
default_wc="${DEFAULT_WORKER_CONNECTIONS:-1027}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

addr="${base#*://}"
addr="${addr%%/*}"
ip="${addr%:*}"
port="${addr##*:}"

failed=0
bad() {
  echo "falhou: $*" >&2
  failed=1
}

lbx() { docker exec "$lb" "$@"; }

conf=$(lbx nginx -T 2>/dev/null)
current=$(sed -n 's/^ *worker_connections *\([0-9][0-9]*\);.*/\1/p' <<<"$conf" | head -n1)
workers=$(lbx ps | grep -c 'nginx: worker' || true)
test -n "$current"
test "$workers" -gt 0
effective=$((current < default_wc ? current : default_wc))
per_worker=$((effective / 2))
capacity=$((workers * per_worker))
n=$((capacity + 50))

grep -E '^ *(worker_processes|worker_connections)' <<<"$conf"
echo "worker_connections em uso: $current; padrão de referência do k3d: $default_wc"
echo "workers: $workers; conexões de cliente por worker no padrão: $per_worker; conexões a abrir: $n"

nofile=$(lbx sh -c 'for p in $(ps -o pid,args | awk "/^ *[0-9]+ +nginx: worker/ {print \$1}"); do awk "/Max open files/ {print \$4}" /proc/$p/limits; done' | sort -n | head -n1)
echo "nofile do menor worker: $nofile (cada conexão proxied usa 2 descritores; precisa de $((current * 2)))"
if [ "$nofile" -lt $((current * 2)) ]; then
  bad "nofile $nofile menor que 2 x worker_connections ($((current * 2)))"
fi

ulimit -n "$(ulimit -Hn)" 2>/dev/null || true
echo "ulimit -n do cliente: $(ulimit -n)"

established() {
  lbx netstat -tn | awk -v side="$1" '
    $6 == "ESTABLISHED" && (side == "client" ? $4 : $5) ~ /:80$/ { c++ }
    END { print c + 0 }'
}

tmp="$(mktemp -d)"
holder=""
cleanup() {
  if [ -n "$holder" ]; then
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python3 -I "$here/hold_connections.py" "$ip" "$port" "$n" >"$tmp/held" &
holder=$!

for _ in $(seq 1 120); do
  [ -s "$tmp/held" ] && break
  kill -0 "$holder" 2>/dev/null || break
  sleep 1
done
echo "cliente: $(cat "$tmp/held")"
[ -s "$tmp/held" ] || { echo "o cliente não abriu as conexões" >&2; exit 1; }

for _ in $(seq 1 30); do
  before_upstream=$(established upstream)
  [ "$before_upstream" -ge "$n" ] && break
  sleep 1
done
before_client=$(established client)
echo "no load balancer antes do smoke: $before_client do cliente, $before_upstream para o Traefik"

if timeout 120 bash "$repo/scripts/smoke.sh" "$base" "$host"; then
  echo "smoke ok com $n conexões ociosas abertas"
else
  bad "smoke com $n conexões ociosas abertas"
fi

if timeout 30 kubectl get --raw /readyz --context "$ctx"; then
  echo
  echo "kubectl pela 6443 ok"
else
  bad "kubectl pelo load balancer"
fi

after_client=$(established client)
after_upstream=$(established upstream)
echo "no load balancer depois do smoke: $after_client do cliente, $after_upstream para o Traefik"
if [ "$before_upstream" -le "$capacity" ] || [ "$after_upstream" -le "$capacity" ]; then
  bad "não passaram das $capacity conexões que o limite padrão comporta (antes: $before_upstream, depois: $after_upstream)"
fi

alerts=$(docker logs --since "$since" "$lb" 2>&1 | grep -F 'worker_connections are not enough' || true)
if [ -n "$alerts" ]; then
  echo "$alerts" | head -n 3
  bad "o nginx do load balancer esgotou worker_connections ($(wc -l <<<"$alerts") alertas)"
fi

[ "$failed" -eq 0 ]
echo "load balancer manteve $after_upstream conexões ociosas, acima das $capacity do padrão, e respondeu ao smoke e ao kubectl"
