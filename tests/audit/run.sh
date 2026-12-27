#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o teste cria um pod, um Secret e uma ServiceAccount no default; só roda no runner do CI" >&2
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
streams=()

cleanup() {
  [ "${#streams[@]}" -eq 0 ] || kill "${streams[@]}" 2>/dev/null || true
  kubectl delete pod,secret,configmap,serviceaccount "$name" -n default --ignore-not-found --now --context "$ctx" || true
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
image=$(kubectl get deployment tasks-api -n tasks-prod --context "$ctx" -o jsonpath='{.spec.template.spec.containers[0].image}')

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

echo "== chamadas de $user em objetos com o nome $name"
secret_yaml() { kubectl create secret generic "$name" -n default --from-literal=value="$value" --from-literal=step="$1" --dry-run=client -o yaml; }
secret_yaml create | kubectl create --context "$ctx" -f -
secret_yaml update | kubectl replace --context "$ctx" -f -
kubectl patch secret "$name" -n default --context "$ctx" -p '{"stringData":{"step":"patch"}}'
kubectl create configmap "$name" -n default --from-literal=value="$name" --context "$ctx"
read_secret=$(kubectl get secret "$name" -n default --context "$ctx" -o jsonpath='{.data.value}')
read_configmap=$(kubectl get configmap "$name" -n default --context "$ctx" -o jsonpath='{.data.value}')
if [ "$read_secret" != "$encoded" ] || [ "$read_configmap" != "$name" ]; then
  echo "FALHOU: o Secret ou o ConfigMap não foi lido" >&2
  exit 1
fi
kubectl create serviceaccount "$name" -n default --context "$ctx"
token=$(kubectl create token "$name" -n default --context "$ctx")
kubectl run "$name" -n default --image="$image" --restart=Never --context "$ctx" --command -- sleep 600
kubectl wait --for=condition=Ready "pod/$name" -n default --timeout=120s --context "$ctx"
kubectl exec "$name" -n default --context "$ctx" -- true
kubectl attach "$name" -n default --context "$ctx" >"$work/attach" 2>&1 &
streams+=("$!")
kubectl port-forward "pod/$name" :8000 -n default --context "$ctx" >"$work/portforward" 2>&1 &
streams+=("$!")

full="$work/audit.log"
probe="$work/probe.log"
end=$((SECONDS + limit))
while :; do
  in_server "cat $dir/audit*.log" >"$full" 2>/dev/null || true
  grep -F "$name" "$full" >"$probe" || true
  opened=$(for sub in exec attach portforward; do events "$probe" "$name" "pods/$sub" 'get create'; done | wc -l)
  if [ "$opened" -eq 3 ] || [ "$SECONDS" -ge "$end" ]; then break; fi
  sleep 2
done

for call in "create 201" "update 200" "patch 200" "get 200"; do
  check "Secret, ${call% *}" "$(events "$probe" "$name" secrets/ "${call% *}")" "$user default/$name ${call#* }"
done
for sub in exec attach portforward; do
  check "pod, $sub" "$(events "$probe" "$name" "pods/$sub" 'get create')" "$user default/$name 101"
done
check "token da ServiceAccount" "$(events "$probe" "$name" serviceaccounts/token create)" "$user default/$name 201"
check "linhas do ConfigMap lido" "$(events "$probe" "$name" configmaps/ 'get create' | wc -l)" 0
check "linhas com o valor do Secret ou o token" "$(grep -cF -e "$value" -e "$encoded" -e "$token" "$full" || true)" 0
check "linhas fora do nível Metadata" "$(jq -n '[inputs | select(.level != "Metadata")] | length' "$full")" 0
check "linhas de recurso fora da política" "$(jq -n '[inputs.objectRef | .resource + "/" + (.subresource // "")
  | select(test("^(secrets/|pods/(exec|attach|portforward)|serviceaccounts/token)$") | not)] | length' "$full")" 0

if [ -s "$full" ]; then
  jq -rs --argjson bytes "$(wc -c <"$full")" '
    (map(.requestReceivedTimestamp | sub("\\.[0-9]+Z$"; "Z") | fromdate) | [min, max]) as [$first, $last]
    | "volume do audit log: \($bytes / 1e6 * 100 | round / 100) MB e \(length) linhas em \(($last - $first) / 60 | round) min, \($bytes / 1e6 / (($last - $first) / 3600) * 100 | round / 100) MB por hora"' "$full"
fi

[ "$failed" -eq 0 ]
echo "audit log conferido em $SECONDS s"
