#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o teste cria pods de sonda no default, no tasks-dev, no monitoring e no argocd; só roda no runner do CI" >&2
  exit 2
fi

ctx="${CONTEXT:-k3d-homelab}"
limit="${CONTROLS_LIMIT_S:-60}"
pod="controls-probe-$$"
answer=""
failed=0
probes=()
api_labels='{app.kubernetes.io/name: tasks-api}'
no_attestation='webhook "policy.sigstore.dev" denied the request*tasks-api-provenance*no valid bundles exist in registry'
no_image_volume="ValidatingAdmissionPolicy 'deny-image-volumes' with binding 'deny-image-volumes' denied request"
not_restricted='violates PodSecurity "restricted:latest"*privileged'

probe='import socket, sys
ip = socket.gethostbyname(sys.argv[1])
try:
    socket.create_connection((ip, int(sys.argv[2])), 3).close()
    print("aberto", ip)
except OSError as err:
    print("bloqueado", ip, type(err).__name__)'

manifest() {
  local ns="$1" name="$2" labels="$3" image="$4" volume="${5:-}" privileged="${6:-false}"
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $ns
  labels: $labels
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: api
      image: $image
      command: ["sleep", "1200"]
      securityContext:
        privileged: $privileged
        allowPrivilegeEscalation: $privileged
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
YAML
  if [ -n "$volume" ]; then
    printf '  volumes:\n    - name: extra\n      image:\n        reference: %s\n' "$volume"
  fi
}

start_probe() {
  local ns="$1" name="$pod-$2" labels="$3"
  probes+=("$ns/$name")
  manifest "$ns" "$name" "$labels" "$prod_image" | kubectl create --context "$ctx" -f -
}

delete_probes() {
  local probe_pod
  for probe_pod in "${probes[@]}"; do
    kubectl delete pod "${probe_pod#*/}" -n "${probe_pod%%/*}" --ignore-not-found --now --context "$ctx" || true
  done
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
  local want="$1" label="$2" denial="$3" body="" got="" out="" end=$((SECONDS + limit))
  body=$(manifest "$4" "$pod" "$api_labels" "${@:5}")
  while [ -z "$got" ] && [ "$SECONDS" -lt "$end" ]; do
    if out=$(kubectl create --dry-run=server --context "$ctx" -f - <<<"$body" 2>&1); then
      got=admitida
    elif [[ "$out" == *$denial* ]]; then
      got=negada
    else
      sleep 2
    fi
  done
  if [ "$got" != "$want" ]; then
    echo "FALHOU: $label no $4: esperado $want, veio ${got:-outra resposta}: $out" >&2
    return 1
  fi
  echo "ok: $label no $4: $got: $out"
}

expect_secret_access() {
  local want="$1" ns="$2" workload="$3" account target verb got tries=0
  shift 3
  account=$(kubectl get "$workload" -n "$ns" --context "$ctx" -o jsonpath='{.spec.template.spec.serviceAccountName}')
  if [ -z "$account" ]; then
    echo "FALHOU: $workload do $ns sem ServiceAccount própria" >&2
    return 1
  fi
  for target in "$@"; do
    for verb in get list watch; do
      got=$(kubectl auth can-i "$verb" secrets -n "$target" --as "system:serviceaccount:$ns:$account" --context "$ctx" 2>/dev/null) || true
      if [ "$got" != "$want" ]; then
        echo "FALHOU: $ns/$account, $verb secrets no $target: esperado $want, veio ${got:-nada}" >&2
        return 1
      fi
      tries=$((tries + 1))
    done
  done
  echo "ok: $ns/$account lê Secrets em $*: $want ($tries consultas)"
}

expect_privilege() {
  local want="$1" label="$2" got="" end=$((SECONDS + limit))
  until got=$(kubectl exec -n tasks-dev postgres-0 --context "$ctx" -- psql -X -U postgres -d tasks -tAc "select $3") && [ -n "$got" ]; do
    if [ "$SECONDS" -ge "$end" ]; then
      echo "FALHOU: $label: o postgres-0 do tasks-dev não respondeu em ${limit} s" >&2
      return 1
    fi
    sleep 2
  done
  if [ "$got" != "$want" ]; then
    echo "FALHOU: $label: esperado $want, veio $got" >&2
    return 1
  fi
  echo "ok: $label: $got"
}

trap delete_probes EXIT

prod_image=$(kubectl get deployment tasks-api -n tasks-prod --context "$ctx" -o jsonpath='{.spec.template.spec.containers[0].image}')
unattested="${prod_image%%:*}:sha-9484d6d@sha256:c955d232b193d2349c95c29990a86ba8e142abd90c7255d1667f406a4bc60624"

start_probe default api "$api_labels"
start_probe monitoring grafana '{app.kubernetes.io/name: grafana}'
start_probe monitoring no-label '{}'
start_probe argocd controller '{app.kubernetes.io/name: argocd-application-controller, app.kubernetes.io/instance: argocd}'
start_probe argocd repo-server '{app.kubernetes.io/name: argocd-repo-server}'
start_probe tasks-dev other '{app.kubernetes.io/name: controls-probe}'
for probe_pod in "${probes[@]}"; do
  kubectl wait --for=condition=Ready "pod/${probe_pod#*/}" -n "${probe_pod%%/*}" --timeout=120s --context "$ctx"
done

echo "== rede: quem pode alcançar resolve o nome e conecta"
expect_connection aberto 1 "API do tasks-prod -> Postgres do tasks-prod" tasks-prod deployment/tasks-api postgres 5432
read -r _ postgres_ip <<<"$answer"
expect_connection aberto 1 "API do tasks-dev -> Postgres do tasks-dev" tasks-dev deployment/tasks-api postgres 5432
expect_connection aberto 1 "pod no default com o label da API -> API do Kubernetes" default "$pod-api" kubernetes.default.svc 443
read -r _ kubernetes_ip <<<"$answer"
expect_connection aberto 1 "pod no monitoring com o label do Grafana -> Loki" monitoring "$pod-grafana" loki 3100
read -r _ loki_ip <<<"$answer"
expect_connection aberto 1 "pod no monitoring com o label do Grafana -> Prometheus" monitoring "$pod-grafana" kube-prometheus-stack-prometheus 9090
read -r _ prometheus_ip <<<"$answer"
expect_connection aberto 1 "pod no argocd com os labels do controller -> Redis do Argo CD" argocd "$pod-controller" argocd-redis 6379
read -r _ redis_ip <<<"$answer"
expect_connection aberto 1 "pod no argocd com o label do repo-server -> github.com" argocd "$pod-repo-server" github.com 443
read -r _ github_ip <<<"$answer"
expect_connection aberto 1 "pod no default com o label da API -> Traefik" default "$pod-api" traefik.kube-system.svc 443
read -r _ traefik_ip <<<"$answer"
probe_ip=$(kubectl get pods -n monitoring -l app.kubernetes.io/name=blackbox-exporter --context "$ctx" -o jsonpath='{.items[0].status.podIP}')

echo "== rede: nos mesmos IPs, os outros são bloqueados 3 vezes seguidas"
expect_connection bloqueado 3 "pod no default com o label da API -> Postgres do tasks-prod" default "$pod-api" "$postgres_ip" 5432 || failed=1
expect_connection bloqueado 3 "API do tasks-dev -> Postgres do tasks-prod" tasks-dev deployment/tasks-api "$postgres_ip" 5432 || failed=1
expect_connection bloqueado 3 "API do tasks-prod -> API do Kubernetes" tasks-prod deployment/tasks-api "$kubernetes_ip" 443 || failed=1
expect_connection bloqueado 3 "pod no tasks-dev com outro label -> API do Kubernetes" tasks-dev "$pod-other" "$kubernetes_ip" 443 || failed=1
expect_connection bloqueado 3 "pod no default -> Loki" default "$pod-api" "$loki_ip" 3100 || failed=1
expect_connection bloqueado 3 "pod no default -> Prometheus" default "$pod-api" "$prometheus_ip" 9090 || failed=1
expect_connection bloqueado 3 "pod no default -> Redis do Argo CD" default "$pod-api" "$redis_ip" 6379 || failed=1
expect_connection bloqueado 3 "pod no monitoring sem label -> github.com" monitoring "$pod-no-label" "$github_ip" 443 || failed=1
expect_connection bloqueado 3 "pod no monitoring sem label -> Traefik" monitoring "$pod-no-label" "$traefik_ip" 443 || failed=1
expect_connection bloqueado 3 "pod no monitoring com o label do Grafana -> sonda do prod" monitoring "$pod-grafana" "$probe_ip" 9115 || failed=1

echo "== rede: depois dos bloqueios, os mesmos IPs ainda respondem a quem pode"
expect_connection aberto 1 "API do tasks-prod -> Postgres do tasks-prod" tasks-prod deployment/tasks-api "$postgres_ip" 5432 || failed=1
expect_connection aberto 1 "pod no default com o label da API -> API do Kubernetes" default "$pod-api" "$kubernetes_ip" 443 || failed=1
expect_connection aberto 1 "pod no monitoring com o label do Grafana -> Loki" monitoring "$pod-grafana" "$loki_ip" 3100 || failed=1
expect_connection aberto 1 "pod no monitoring com o label do Grafana -> Prometheus" monitoring "$pod-grafana" "$prometheus_ip" 9090 || failed=1
expect_connection aberto 1 "pod no argocd com os labels do controller -> Redis do Argo CD" argocd "$pod-controller" "$redis_ip" 6379 || failed=1
expect_connection aberto 1 "pod no argocd com o label do repo-server -> github.com" argocd "$pod-repo-server" "$github_ip" 443 || failed=1
expect_connection aberto 1 "pod no default com o label da API -> Traefik" default "$pod-api" "$traefik_ip" 443 || failed=1

echo "== admissão no tasks-prod: o mesmo pod com --dry-run=server, só mudam a imagem e o volume"
expect_admission admitida "${prod_image##*/}" "$no_attestation" tasks-prod "$prod_image" || failed=1
expect_admission negada "${unattested##*/}" "$no_attestation" tasks-prod "$unattested" || failed=1
expect_admission negada "${prod_image##*/} com ${unattested##*/} como volume" "$no_image_volume" tasks-prod "$prod_image" "$unattested" || failed=1

echo "== Pod Security: o mesmo pod com --dry-run=server, só muda o privilégio"
expect_admission admitida "pod restrito" "$not_restricted" tasks-dev "$prod_image" || failed=1
for ns in tasks-dev tasks-prod monitoring; do
  expect_admission negada "pod privilegiado" "$not_restricted" "$ns" "$prod_image" "" true || failed=1
done

echo "== banco do tasks-dev: o dono cria e a API só tem DML"
expect_privilege t "tasks com CREATE no schema public" "has_schema_privilege('tasks', 'public', 'CREATE')" || failed=1
expect_privilege t "tasks_app com INSERT em tasks" "has_table_privilege('tasks_app', 'public.tasks', 'INSERT')" || failed=1
expect_privilege f "tasks_app com CREATE no schema public" "has_schema_privilege('tasks_app', 'public', 'CREATE')" || failed=1
expect_privilege f "tasks_app membro de tasks" "pg_has_role('tasks_app', 'tasks', 'MEMBER')" || failed=1
expect_privilege f "tasks_app com TRUNCATE em tasks" "has_table_privilege('tasks_app', 'public.tasks', 'TRUNCATE')" || failed=1
expect_privilege f "tasks_app com INSERT em schema_migrations" "has_table_privilege('tasks_app', 'public.schema_migrations', 'INSERT')" || failed=1

echo "== Secrets: o cert-manager lê, os seis componentes de observabilidade não, o Argo CD só lê os do argocd, e o Traefik não lê os do argocd nem do cert-manager"
expect_secret_access yes cert-manager deployment/cert-manager tasks-prod cert-manager argocd monitoring || failed=1
expect_secret_access yes kube-system deployment/traefik tasks-prod || failed=1
expect_secret_access no kube-system deployment/traefik cert-manager argocd || failed=1
for workload in deployment/alloy deployment/kube-prometheus-stack-grafana deployment/kube-prometheus-stack-kube-state-metrics statefulset/loki \
  statefulset/prometheus-kube-prometheus-stack-prometheus statefulset/alertmanager-kube-prometheus-stack-alertmanager; do
  expect_secret_access no monitoring "$workload" tasks-prod cert-manager argocd monitoring || failed=1
done
for workload in statefulset/argocd-application-controller deployment/argocd-server; do
  expect_secret_access yes argocd "$workload" argocd || failed=1
  expect_secret_access no argocd "$workload" tasks-prod cert-manager monitoring || failed=1
done

echo "== UID do node-exporter: ele vê o /proc do host, e outro pod com o mesmo UID entregaria o token a ele"
shared_uid=$(kubectl get pods -A -o json --context "$ctx" | jq -r '
  def uids: .spec.securityContext.runAsUser as $pod
    | [(.spec.initContainers // [])[], .spec.containers[] | .securityContext.runAsUser // $pod];
  .items as $pods
  | [$pods[] | select(.metadata.namespace == "node-exporter") | uids[]] | unique as $exporter
  | if ($exporter | length) != 1 or ($exporter[0] // 0) == 0 then
      "o node-exporter não tem um UID único, declarado e diferente de 0: \($exporter)"
    else
      $pods[] | select(.metadata.namespace != "node-exporter") | select(uids | index($exporter[0]))
      | "\(.metadata.namespace)/\(.metadata.name) usa o UID \($exporter[0])"
    end
')
if [ -z "$shared_uid" ]; then
  echo "ok: nenhum outro pod usa o UID do node-exporter"
else
  echo "FALHOU: $shared_uid" >&2
  failed=1
fi

server=$(kubectl get nodes -l node-role.kubernetes.io/control-plane --context "$ctx" -o jsonpath='{.items[0].metadata.name}')
encryption=$(docker exec "$server" k3s secrets-encrypt status 2>/dev/null | grep '^Encryption Status:' || true)
if [ "$encryption" = "Encryption Status: Enabled" ]; then
  echo "ok: Secrets cifrados no datastore do $server"
else
  echo "FALHOU: cifra de Secrets no $server: ${encryption:-sem resposta}" >&2
  failed=1
fi

[ "$failed" -eq 0 ]
echo "controles de rede, de admissão, do banco, de leitura de Secrets e do UID do node-exporter conferidos em $SECONDS s"
