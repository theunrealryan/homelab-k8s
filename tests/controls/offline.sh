#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o teste corta a internet do cluster e derruba o webhook de admissão; só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
network=k3d-homelab
limit="${OFFLINE_LIMIT_S:-60}"
webhook_limit="${OFFLINE_WEBHOOK_LIMIT_S:-90}"
webhook_label=control-plane=policy-controller-webhook
pod="offline-probe-$$"
answer=""
cut=0
failed=0

probe='import socket, sys
try:
    ip = socket.gethostbyname(sys.argv[1])
except OSError as err:
    print("bloqueado", "sem-ip", type(err).__name__)
    sys.exit()
try:
    socket.create_connection((ip, int(sys.argv[2])), 3).close()
    print("aberto", ip)
except OSError as err:
    print("bloqueado", ip, type(err).__name__)'

manifest() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $1
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: api
      image: $2
      command: ["sleep", "900"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
YAML
}

outbound_rule() {
  sudo iptables -w "$1" DOCKER-USER -s "$subnet" ! -d "$subnet" -m comment --comment "$pod" -j REJECT
}

restore_internet() {
  [ "$cut" = 1 ] || return 0
  outbound_rule -D
  cut=0
}

cleanup() {
  restore_internet || echo "a regra $pod continua na chain DOCKER-USER" >&2
  kubectl delete pod "$pod" -n default --ignore-not-found --now --context "$ctx" || true
}

expect_connection() {
  local want="$1" label="$2" ns="$3" from="$4" host="$5" port="$6" end=$((SECONDS + limit))
  while :; do
    answer=$(kubectl exec -n "$ns" "$from" -c api --context "$ctx" -- python -c "$probe" "$host" "$port") || true
    [[ "$answer" != "$want "* ]] || break
    if [ "$SECONDS" -ge "$end" ]; then
      echo "FALHOU: $label: esperado $want em até ${limit} s, última resposta: ${answer:-nenhuma}" >&2
      return 1
    fi
    sleep 1
  done
  echo "ok: $label: $answer"
}

expect_internal_traffic() {
  local node ip
  while read -r node ip; do
    expect_connection aberto "pod no default -> kubelet do $node" default "$pod" "$ip" 10250 || failed=1
  done <<<"$nodes"
  expect_connection aberto "API do tasks-prod -> Postgres do tasks-prod" tasks-prod deployment/tasks-api postgres 5432 || failed=1
}

admission() {
  if out=$(manifest tasks-prod "$1" | kubectl create --dry-run=server --context "$ctx" -f - 2>&1); then
    echo "admitida: $out"
  elif [[ "$out" != *'webhook "policy.sigstore.dev" denied the request'*'tasks-api-provenance'* ]]; then
    echo "sem veredito: $out"
  elif [[ "$out" == *'no valid bundles exist in registry'* ]]; then
    echo "negada pela política: $out"
  elif [[ "$out" == *'dial tcp'* ]]; then
    echo "negada por falta de rede: $out"
  else
    echo "negada por outro motivo: $out"
  fi
}

expect_admission() {
  local want="$1" image="$2" got="" start="$SECONDS" began=0
  while :; do
    began="$SECONDS"
    got=$(admission "$image")
    [[ "$got" != "$want: "* ]] || break
    if [ "$((SECONDS - start))" -ge "$limit" ]; then
      echo "FALHOU: ${image##*/} no tasks-prod: esperado '$want' em até ${limit} s, veio '$got'" >&2
      return 1
    fi
    sleep 2
  done
  echo "ok: ${image##*/} no tasks-prod em $((SECONDS - began)) s: $got"
}

webhook_pods() {
  kubectl get pods -n cosign-system -l "$webhook_label" --context "$ctx" "$@"
}

recreate_webhook() {
  local start="$SECONDS" old new
  old=$(webhook_pods -o name | sort)
  kubectl delete pod -n cosign-system -l "$webhook_label" --now --context "$ctx"
  new=$(webhook_pods -o name | sort)
  if [ -z "$new" ] || [ -n "$(comm -12 <(echo "$old") <(echo "$new"))" ]; then
    echo "FALHOU: os pods do webhook não foram recriados: $new" >&2
    return 1
  fi
  if ! kubectl wait --for=condition=Ready pod -n cosign-system -l "$webhook_label" --timeout="${webhook_limit}s" --context "$ctx" ||
    ! kubectl rollout status deployment/policy-controller-webhook -n cosign-system --timeout=30s --context "$ctx"; then
    webhook_pods -o wide >&2
    kubectl logs -n cosign-system -l "$webhook_label" --tail=200 --context "$ctx" | grep '^panic' >&2 || true
    echo "FALHOU: webhook sem internet não ficou Ready em ${webhook_limit} s" >&2
    return 1
  fi
  echo "ok: webhook recriado sem internet, Ready em $((SECONDS - start)) s"
}

api_status() {
  kubectl get pod "$1" -n tasks-prod --context "$ctx" -o jsonpath='{range .status.containerStatuses[?(@.name=="api")]}{.containerID} {.ready} {.restartCount}{end}'
}

restart_prod_api() {
  local start="$SECONDS" name node before after ready restarts running
  read -r name node < <(kubectl get pods -n tasks-prod -l app.kubernetes.io/name=tasks-api --field-selector=status.phase=Running --context "$ctx" -o jsonpath='{.items[0].metadata.name} {.items[0].spec.nodeName}{"\n"}')
  read -r before _ < <(api_status "$name"; echo)
  docker exec "$node" crictl stop "${before#containerd://}"
  while :; do
    read -r after ready restarts < <(api_status "$name"; echo)
    [ "$after" = "$before" ] || [ "$ready" != true ] || break
    if [ "$((SECONDS - start))" -ge "$limit" ]; then
      running=$(docker exec "$node" crictl ps -q --no-trunc --name '^api$' --label "io.kubernetes.pod.name=$name")
      echo "FALHOU: status do $name parado há $limit s: a API do Kubernetes mostra ${after#containerd://} (ready=$ready), e no nó roda ${running:-nenhum}" >&2
      return 1
    fi
    sleep 1
  done
  echo "ok: container api do $name reiniciado no $node e status atualizado em $((SECONDS - start)) s (restartCount=$restarts)"
}

prod_image=$(kubectl get deployment tasks-api -n tasks-prod --context "$ctx" -o jsonpath='{.spec.template.spec.containers[0].image}')
unattested="${prod_image%%:*}:sha-9484d6d@sha256:c955d232b193d2349c95c29990a86ba8e142abd90c7255d1667f406a4bc60624"
webhook_image=$(kubectl get deployment policy-controller-webhook -n cosign-system --context "$ctx" -o jsonpath='{.spec.template.spec.containers[0].image}')
subnet=$(docker network inspect "$network" -f '{{(index .IPAM.Config 0).Subnet}}')
nodes=$(kubectl get nodes --context "$ctx" -o jsonpath='{range .items[*]}{.metadata.name} {.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')

trap cleanup EXIT

echo "== com internet: imagem do webhook nos nós e pod de sonda"
while read -r node _; do
  docker exec "$node" crictl pull "$webhook_image"
done <<<"$nodes"
manifest default "$prod_image" | kubectl create --context "$ctx" -f -
kubectl wait --for=condition=Ready "pod/$pod" -n default --timeout=120s --context "$ctx"
expect_connection aberto "pod no default -> ghcr.io" default "$pod" ghcr.io 443
read -r _ ghcr_ip <<<"$answer"
expect_connection aberto "pod no default -> raiz TUF" default "$pod" tuf-repo-cdn.sigstore.dev 443
read -r _ tuf_ip <<<"$answer"
expect_internal_traffic
[ "$failed" -eq 0 ]

echo "== corte: $subnet não sai para fora da rede do k3d"
outbound_rule -I
cut=1
expect_connection bloqueado "pod no default -> ghcr.io pelo mesmo IP" default "$pod" "$ghcr_ip" 443
expect_connection bloqueado "pod no default -> raiz TUF pelo mesmo IP" default "$pod" "$tuf_ip" 443
expect_connection bloqueado "pod no default -> raiz TUF pelo nome" default "$pod" tuf-repo-cdn.sigstore.dev 443
expect_internal_traffic
[ "$failed" -eq 0 ]

echo "== sem internet: o webhook sobe, o status do prod anda e nenhuma imagem entra"
recreate_webhook || failed=1
restart_prod_api || failed=1
expect_admission "negada por falta de rede" "$prod_image" || failed=1
expect_admission "negada por falta de rede" "$unattested" || failed=1
expect_connection bloqueado "pod no default -> ghcr.io pelo mesmo IP, no fim do corte" default "$pod" "$ghcr_ip" 443 || failed=1

echo "== internet de volta: os mesmos pods do webhook passam a verificar"
restore_internet
expect_connection aberto "pod no default -> ghcr.io" default "$pod" ghcr.io 443
expect_admission admitida "$prod_image" || failed=1
expect_admission "negada pela política" "$unattested" || failed=1
webhook_pods -o wide

[ "$failed" -eq 0 ]
echo "cluster sem internet conferido em $SECONDS s"
