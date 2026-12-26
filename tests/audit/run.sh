#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o teste cria um Secret no default e abre um exec no tasks-dev; só roda no runner do CI" >&2
  exit 2
fi

ctx="${CONTEXT:-k3d-homelab}"
limit="${AUDIT_LIMIT_S:-30}"
data=/var/lib/rancher/k3s/server
dir=$data/logs
name="audit-probe-$$"
value="audit-$(openssl rand -hex 16)"
encoded=$(printf %s "$value" | base64 -w0)
work=$(mktemp -d)
failed=0

cleanup() {
  kubectl delete secret,configmap "$name" -n default --ignore-not-found --context "$ctx" || true
  rm -rf "$work"
}
trap cleanup EXIT

check() {
  if [ "$2" = "$3" ]; then
    echo "ok: $1: $2"
  else
    echo "FALHOU: $1: esperado $3, veio ${2:-nada}" >&2
    failed=1
  fi
}

in_server() { MSYS_NO_PATHCONV=1 docker exec "$server" sh -c "$1"; }

events() {
  jq -r --arg name "$2" --arg resource "$3" --arg verbs "$4" '
    select(.objectRef.name == $name and .objectRef.resource + "/" + (.objectRef.subresource // "") == $resource)
    | select(.verb as $verb | $verbs | split(" ") | index($verb))
    | "\(.user.username) \(.objectRef.namespace)/\(.objectRef.name) \(.responseStatus.code)"' "$1" | sort -u
}

server=$(kubectl get nodes -l node-role.kubernetes.io/control-plane --context "$ctx" -o jsonpath='{.items[0].metadata.name}')
user=$(kubectl auth whoami --context "$ctx" -o jsonpath='{.status.userInfo.username}')
pod=$(kubectl get pods -n tasks-dev -l app.kubernetes.io/name=tasks-api --field-selector status.phase=Running --context "$ctx" -o jsonpath='{.items[0].metadata.name}')

echo "== args do kube-apiserver no $server"
docker logs "$server" 2>&1 | grep 'Running kube-apiserver' | tail -n 1 | tr ' ' '\n' >"$work/args" || true
for arg in audit-policy-file=/etc/rancher/k3s/audit-policy.yaml "audit-log-path=$dir/audit.log" \
  audit-log-maxage=30 audit-log-maxbackup=10 audit-log-maxsize=100; do
  check "${arg%%=*}" "$(sed -n "s|^--${arg%%=*}=||p" "$work/args")" "${arg#*=}"
done

echo "== permissões"
check "diretório de dados do K3s" "$(in_server "stat -c '%a %u' $data")" "700 0"
check "diretório do log" "$(in_server "stat -c '%a %u' $dir" 2>/dev/null || true)" "700 0"
check "arquivo do log" "$(in_server "stat -c '%a %u' $dir/audit.log" 2>/dev/null || true)" "600 0"

echo "== um Secret, um ConfigMap e um exec, todos por $user"
kubectl create secret generic "$name" -n default --from-literal=value="$value" --context "$ctx"
kubectl create configmap "$name" -n default --from-literal=value="$name" --context "$ctx"
read_secret=$(kubectl get secret "$name" -n default --context "$ctx" -o jsonpath='{.data.value}')
read_configmap=$(kubectl get configmap "$name" -n default --context "$ctx" -o jsonpath='{.data.value}')
if [ "$read_secret" != "$encoded" ] || [ "$read_configmap" != "$name" ]; then
  echo "FALHOU: o Secret ou o ConfigMap não foi lido" >&2
  exit 1
fi
kubectl exec -n tasks-dev "$pod" -c api --context "$ctx" -- python -c "print('$name')"

full="$work/audit.log"
probe="$work/probe.log"
end=$((SECONDS + limit))
while :; do
  in_server "cat $dir/audit*.log" >"$full" 2>/dev/null || true
  grep -F "$name" "$full" >"$probe" || true
  if [ -n "$(events "$probe" "$pod" pods/exec 'get create')" ] || [ "$SECONDS" -ge "$end" ]; then break; fi
  sleep 2
done

check "criação do Secret" "$(events "$probe" "$name" secrets/ create)" "$user default/$name 201"
check "leitura do Secret" "$(events "$probe" "$name" secrets/ get)" "$user default/$name 200"
check "exec no pod" "$(events "$probe" "$pod" pods/exec 'get create')" "$user tasks-dev/$pod 101"
check "linhas do ConfigMap lido" "$(events "$probe" "$name" configmaps/ 'get create' | wc -l)" 0
check "linhas com o valor do Secret" "$(grep -cF -e "$value" -e "$encoded" "$full" || true)" 0
check "linhas de recurso fora da política" "$(jq -r '.objectRef | .resource + "/" + (.subresource // "")' "$full" |
  grep -cvxE 'secrets/|pods/(exec|attach|portforward)' || true)" 0

if [ -s "$full" ]; then
  jq -rs --argjson bytes "$(wc -c <"$full")" '
    (map(.requestReceivedTimestamp | sub("\\.[0-9]+Z$"; "Z") | fromdate) | [min, max]) as [$first, $last]
    | "volume do audit log: \($bytes / 1e6 * 100 | round / 100) MB e \(length) linhas em \(($last - $first) / 60 | round) min, \($bytes / 1e6 / (($last - $first) / 3600) * 100 | round / 100) MB por hora"' "$full"
fi

[ "$failed" -eq 0 ]
echo "audit log conferido em $SECONDS s"
