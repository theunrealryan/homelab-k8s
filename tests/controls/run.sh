#!/usr/bin/env bash
set -euo pipefail

ctx="${CONTEXT:-k3d-homelab}"
limit="${CONTROLS_LIMIT_S:-60}"
pod="controls-probe-$$"
answer=""
failed=0

probe='import socket, sys
ip = socket.gethostbyname(sys.argv[1])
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
  labels:
    app.kubernetes.io/name: tasks-api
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
      command: ["sleep", "600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
YAML
  if [ -n "${3:-}" ]; then
    printf '  volumes:\n    - name: extra\n      image:\n        reference: %s\n' "$3"
  fi
}

expect_connection() {
  local want="$1" times="$2" label="$3" ns="$4" from="$5" host="$6" port="$7"
  local tries=0 streak=0 end=$((SECONDS + limit))
  while [ "$streak" -lt "$times" ]; do
    if [ "$SECONDS" -ge "$end" ]; then
      echo "FALHOU: $label: esperado $want ($times seguidas em até ${limit} s), última resposta: ${answer:-nenhuma}" >&2
      return 1
    fi
    [ "$tries" -eq 0 ] || sleep 1
    tries=$((tries + 1))
    answer=$(kubectl exec -n "$ns" "$from" -c api --context "$ctx" -- python -c "$probe" "$host" "$port") || true
    if [[ "$answer" == "$want "* ]]; then streak=$((streak + 1)); else streak=0; fi
  done
  echo "ok: $label: $answer (tentativas: $tries)"
}

expect_admission() {
  local want="$1" image="$2" volume="${3:-}" got="" out="" end=$((SECONDS + limit))
  local label="${image##*/}${volume:+ com ${volume##*/} como volume}"
  local denial='webhook "policy.sigstore.dev" denied the request*tasks-api-provenance*no valid bundles exist in registry'
  [ -z "$volume" ] || denial="ValidatingAdmissionPolicy 'deny-image-volumes' with binding 'deny-image-volumes' denied request"
  while [ -z "$got" ] && [ "$SECONDS" -lt "$end" ]; do
    if out=$(manifest tasks-prod "$image" "$volume" | kubectl create --dry-run=server --context "$ctx" -f - 2>&1); then
      got=admitida
    elif [[ "$out" == *$denial* ]]; then
      got=negada
    else
      sleep 2
    fi
  done
  if [ "$got" != "$want" ]; then
    echo "FALHOU: $label no tasks-prod: esperado $want, veio ${got:-outra resposta}: $out" >&2
    return 1
  fi
  echo "ok: $label no tasks-prod: $got: $out"
}

expect_secret_access() {
  local want="$1" ns="$2" workload="$3" account target verb got tries=0
  account=$(kubectl get "$workload" -n "$ns" --context "$ctx" -o jsonpath='{.spec.template.spec.serviceAccountName}')
  if [ -z "$account" ]; then
    echo "FALHOU: $workload do $ns sem ServiceAccount própria" >&2
    return 1
  fi
  for target in tasks-prod cert-manager argocd monitoring; do
    for verb in get list; do
      got=$(kubectl auth can-i "$verb" secrets -n "$target" --as "system:serviceaccount:$ns:$account" --context "$ctx" 2>/dev/null) || true
      if [ "$got" != "$want" ]; then
        echo "FALHOU: $ns/$account, $verb secrets no $target: esperado $want, veio ${got:-nada}" >&2
        return 1
      fi
      tries=$((tries + 1))
    done
  done
  echo "ok: $ns/$account lê Secrets: $want ($tries consultas)"
}

trap 'kubectl delete pod "$pod" -n default --ignore-not-found --now --context "$ctx" || true' EXIT

prod_image=$(kubectl get deployment tasks-api -n tasks-prod --context "$ctx" -o jsonpath='{.spec.template.spec.containers[0].image}')
unattested="${prod_image%%:*}:sha-9484d6d@sha256:c955d232b193d2349c95c29990a86ba8e142abd90c7255d1667f406a4bc60624"

manifest default "$prod_image" | kubectl create --context "$ctx" -f -
kubectl wait --for=condition=Ready "pod/$pod" -n default --timeout=120s --context "$ctx"

echo "== rede: quem pode alcançar resolve o nome e conecta"
expect_connection aberto 1 "API do tasks-prod -> Postgres do tasks-prod" tasks-prod deployment/tasks-api postgres 5432
read -r _ postgres_ip <<<"$answer"
expect_connection aberto 1 "API do tasks-dev -> Postgres do tasks-dev" tasks-dev deployment/tasks-api postgres 5432
expect_connection aberto 1 "pod no default com o label da API -> API do Kubernetes" default "$pod" kubernetes.default.svc 443
read -r _ kubernetes_ip <<<"$answer"

echo "== rede: nos mesmos IPs, os outros são bloqueados 3 vezes seguidas"
expect_connection bloqueado 3 "pod no default com o label da API -> Postgres do tasks-prod" default "$pod" "$postgres_ip" 5432 || failed=1
expect_connection bloqueado 3 "API do tasks-dev -> Postgres do tasks-prod" tasks-dev deployment/tasks-api "$postgres_ip" 5432 || failed=1
expect_connection bloqueado 3 "API do tasks-prod -> API do Kubernetes" tasks-prod deployment/tasks-api "$kubernetes_ip" 443 || failed=1
expect_connection aberto 1 "API do tasks-prod -> Postgres do tasks-prod, depois dos bloqueios" tasks-prod deployment/tasks-api "$postgres_ip" 5432 || failed=1

echo "== admissão no tasks-prod: o mesmo pod com --dry-run=server, só mudam a imagem e o volume"
expect_admission admitida "$prod_image" || failed=1
expect_admission negada "$unattested" || failed=1
expect_admission negada "$prod_image" "$unattested" || failed=1

echo "== Secrets: o Traefik lê, os quatro componentes de observabilidade não"
expect_secret_access yes kube-system deployment/traefik || failed=1
expect_secret_access no monitoring deployment/alloy || failed=1
expect_secret_access no monitoring deployment/kube-prometheus-stack-grafana || failed=1
expect_secret_access no monitoring deployment/kube-prometheus-stack-kube-state-metrics || failed=1
expect_secret_access no monitoring statefulset/loki || failed=1

server=$(kubectl get nodes -l node-role.kubernetes.io/control-plane --context "$ctx" -o jsonpath='{.items[0].metadata.name}')
encryption=$(docker exec "$server" k3s secrets-encrypt status 2>/dev/null | grep '^Encryption Status:' || true)
if [ "$encryption" = "Encryption Status: Enabled" ]; then
  echo "ok: Secrets cifrados no datastore do $server"
else
  echo "FALHOU: cifra de Secrets no $server: ${encryption:-sem resposta}" >&2
  failed=1
fi

[ "$failed" -eq 0 ]
echo "bloqueios de rede e de imagem e acesso a Secrets conferidos em $SECONDS s"
