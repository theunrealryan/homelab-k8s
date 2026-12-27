#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
base=$(git merge-base "${BASE_SHA:?defina BASE_SHA com o commit de onde a atualização parte}" HEAD)
if git diff --quiet "$base" HEAD -- infra/terraform; then
  echo "ok: infra/terraform igual ao de $base, não há atualização para ensaiar"
  exit 0
fi

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio cria o cluster homelab e troca a plataforma nele; só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
declare -A host=([tasks-dev]=tasks.dev.localhost [tasks-prod]=tasks.localhost)
failed=0
probe=""
work=$(mktemp -d)
trap '[ -z "$probe" ] || kill "$probe" 2>/dev/null || true; rm -rf "$work"' EXIT

fail() { echo "FALHOU: $*" >&2; exit 1; }
step() { echo "== [${SECONDS}s] $*"; }
tf() { terraform -chdir=infra/terraform "$@"; }
rows() { kubectl exec -n "$1" postgres-0 -c postgres --context "$ctx" -- psql -X -U postgres -d tasks -tAqc "copy (select * from tasks order by id) to stdout"; }
call() {
  local name=$1 path=$2
  shift 2
  curl -s -o /dev/null --cacert "$work/ca.crt" --resolve "$name:8443:127.0.0.1" "$@" "https://$name:8443$path"
}
check() {
  local label=$1
  shift
  step "$label"
  if "$@"; then echo "ok: $label"; else echo "FALHOU: $label" >&2; failed=1; fi
}

watch_prod() {
  local second code
  while :; do
    second=$EPOCHSECONDS
    code=$(call tasks.localhost /ready --max-time 1 -w '%{http_code}') || true
    echo "$second $code" >>"$work/probe.log"
    while [ "$EPOCHSECONDS" -eq "$second" ]; do sleep 0.05; done
  done
}
no_changes() {
  local rc=0
  tf plan -input=false -detailed-exitcode -out=tfplan >/dev/null || rc=$?
  if [ "$rc" -eq 2 ]; then tf show -json tfplan | bash tests/upgrade/plan.sh || true; fi
  return "$rc"
}
settled() {
  for _ in $(seq 1 20); do
    if bash scripts/post-reboot.sh "$ctx"; then return 0; fi
    sleep 15
  done
  return 1
}
argo_compares() {
  local state
  kubectl annotate application tasks-prod -n argocd --context "$ctx" --overwrite argocd.argoproj.io/refresh=hard || return 1
  for _ in $(seq 1 24); do
    state=$(kubectl get application tasks-prod -n argocd --context "$ctx" -o json)
    if jq -e '.metadata.annotations["argocd.argoproj.io/refresh"] | not' <<<"$state" >/dev/null; then
      jq -r '.status.conditions // [] | .[] | "\(.type): \(.message)"' <<<"$state"
      jq -e '[.status.conditions // [] | .[] | select(.type == "ComparisonError")] == []' <<<"$state" >/dev/null
      return
    fi
    sleep 5
  done
  echo "o Argo CD não atualizou a comparação em 120 s"
  return 1
}
same_rows() { rows "$1" | diff -u "$work/$1" -; }

step "plataforma de $base"
git worktree add --detach "$work/base" "$base"
SYNC_REVISION="$base" bash "$work/base/scripts/bootstrap.sh"
mv "$work/base/infra/terraform/terraform.tfstate" infra/terraform/
kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"

step "linhas no dev e no prod pela API"
for ns in tasks-dev tasks-prod; do
  for n in 1 2 3; do
    call "${host[$ns]}" /tasks -fS --max-time 10 -H 'Content-Type: application/json' -d "{\"title\":\"atualização $ns $n\"}"
  done
  rows "$ns" >"$work/$ns"
done

step "plano de $(git rev-parse HEAD) sobre o mesmo state"
tf init -input=false
tf plan -input=false -out=tfplan >/dev/null
tf show -json tfplan | bash tests/upgrade/plan.sh | tee "$work/plan"

watch_prod &
probe=$!
sleep 5
grep -q ' 200$' "$work/probe.log" || fail "a sonda não teve 200 do prod antes da troca"

while read -r _ chart repo old new; do
  helm show crds "$chart" --repo "$repo" --version "$new" >"$work/crds.yaml"
  [ -s "$work/crds.yaml" ] || continue
  present=$(kubectl get --ignore-not-found -o name --context "$ctx" -f "$work/crds.yaml")
  [ -n "$present" ] || continue
  step "CRDs do $chart, de $old para $new"
  kubectl apply --server-side --force-conflicts --context "$ctx" -f "$work/crds.yaml"
  kubectl wait --for=condition=Established --timeout=60s --context "$ctx" -f "$work/crds.yaml"
done < <(grep '^chart: ' "$work/plan")

step "terraform apply"
tf apply -input=false tfplan

check "segundo plano vazio" no_changes
check "nós, pods e workloads prontos" settled
check "controles de rede, de admissão, do banco e de Secrets" bash tests/controls/run.sh
check "o Argo CD compara o tasks-prod sem erro" argo_compares
check "alerta entregue no alert-sink" bash tests/signals/delivery.sh "$ctx"
check "rotas do Ingress" bash tests/ingress/routes.sh
for ns in tasks-dev tasks-prod; do
  check "smoke no $ns" bash scripts/smoke.sh https://127.0.0.1:8443 "${host[$ns]}" "$work/ca.crt"
  check "linhas do $ns iguais às de antes" same_rows "$ns"
done

kill "$probe" || fail "a sonda parou antes do fim"
probe=""
awk '$2 != 200 {down++} END {printf "== prod sem resposta em %d de %d s, da troca ao fim das conferências\n", down, NR}' "$work/probe.log"
[ "$failed" -eq 0 ] || exit 1
echo "ok: plataforma atualizada no lugar em $SECONDS s"
