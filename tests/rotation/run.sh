#!/usr/bin/env bash
set -euo pipefail
set +x

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio troca a senha do tasks_app no tasks-dev e só roda no runner do CI" >&2
  exit 2
fi

ctx=k3d-homelab
ns=tasks-dev
host=tasks.dev.localhost
port=8443
orders="${ROTATE_ORDERS:-documented documented+drop}"
budget_s="${ROTATE_BUDGET_S:-180}"
max_gap_ms="${ROTATE_MAX_GAP_MS:-10000}"
writers="${ROTATE_WRITERS:-3}"
pause="${ROTATE_PAUSE:-0.2}"
repo=$(cd "$(dirname "$0")/../.." && pwd)
tf=(terraform "-chdir=$repo/infra/terraform")
work=$(mktemp -d)
tag="rotate-$$"
start_ms=$(date +%s%3N)

now_ms() { date +%s%3N; }
rel() { awk -v a="$1" -v b="$start_ms" 'BEGIN { printf "%.1f", (a - b) / 1000 }'; }
fail() { echo "FALHOU: $*" >&2; exit 1; }

cleanup() {
  rm -f "$work/run"
  wait 2>/dev/null || true
  kubectl exec -n "$ns" postgres-0 --context "$ctx" -- psql -X -U postgres -d tasks -tAqc "delete from tasks where title like '$tag-%'" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

psql_admin() { kubectl exec -n "$ns" postgres-0 --context "$ctx" -- psql -X -U postgres -d tasks -tAqc "$1"; }
secret_pw() { kubectl get secret postgres-api -n "$ns" --context "$ctx" -o go-template='{{index .data "password" | base64decode}}'; }

connect_as_api() {
  kubectl exec -i -n "$ns" postgres-0 --context "$ctx" -- sh -c 'read -r p || true; PGPASSWORD="$p" psql -X -h "$(hostname -i)" -U tasks_app -d tasks -tAc "select current_user"' 2>"$work/connect.err"
}
login_ok() { [ "$(printf '%s\n' "$1" | connect_as_api || true)" = tasks_app ]; }
login_error() { head -n 1 "$work/connect.err" | sed -E 's/^psql: error: //'; }

kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"
curl_base=(curl -sS --max-time 3 --cacert "$work/ca.crt" --resolve "$host:$port:127.0.0.1")
url="https://$host:$port"

probe_loop() {
  local t c
  while [ -e "$work/run" ]; do
    t=$(now_ms)
    c=$("${curl_base[@]}" -o /dev/null -w '%{http_code}' "$url/ready" 2>/dev/null || true)
    echo "$t ${c:-000}" >>"$work/ready.log"
    sleep 0.1
  done
}

write_loop() {
  local w="$1" n=0 t c id
  while [ -e "$work/run" ]; do
    n=$((n + 1))
    t=$(now_ms)
    c=$("${curl_base[@]}" -o "$work/body$w" -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d "{\"title\":\"$tag-$w-$n\"}" "$url/tasks" 2>/dev/null || true)
    id=-
    if [ "$c" = 201 ]; then id=$(jq -r .id "$work/body$w"); fi
    echo "$t ${c:-000} $id" >>"$work/write$w.log"
    sleep "$pause"
  done
}

load_on() {
  : >"$work/run"
  : >"$work/ready.log"
  for w in $(seq 1 "$writers"); do : >"$work/write$w.log"; done
  probe_loop &
  for w in $(seq 1 "$writers"); do write_loop "$w" & done
}
load_off() {
  rm -f "$work/run"
  wait
}

gap() {
  awk -v ok="$2" '
    $2 != ok { n++; if (!f) { s = $1; f = 1 } }
    $2 == ok && f { if ($1 - s > m) m = $1 - s; f = 0 }
    { l = $1 }
    END { if (f && l - s > m) m = l - s; printf "%d %d\n", n, m }
  ' "$1"
}

new_revisions() {
  "${tf[@]}" console <<<'jsonencode(var.postgres_api_password_revisions)' | jq -c --argjson i "$1" 'fromjson | ."tasks-dev" += $i'
}

terraform_rotate() {
  local revs="$1"
  "${tf[@]}" plan -input=false -no-color -var "postgres_api_password_revisions=$revs" -out="$work/rotate.tfplan" >"$work/plan.txt"
  grep -E '^Plan:' "$work/plan.txt"
  changes=$("${tf[@]}" show -json "$work/rotate.tfplan" | jq -r '.resource_changes[] | select(.change.actions != ["no-op"]) | "\(.address) \(.change.actions | join(","))"')
  if [ "$changes" != 'kubernetes_secret_v1.postgres_api["tasks-dev"] update' ]; then
    printf '%s\n' "$changes" >&2
    fail "o plano muda mais que o Secret postgres-api do tasks-dev"
  fi
  "${tf[@]}" apply -input=false -no-color "$work/rotate.tfplan" >"$work/apply.txt"
  grep -E '^Apply complete' "$work/apply.txt"
}

restart_api() { kubectl rollout restart deployment/tasks-api -n "$ns" --context "$ctx"; }
wait_api() { kubectl rollout status deployment/tasks-api -n "$ns" --context "$ctx" --timeout=180s; }
apply_role() { bash "$repo/scripts/app-role.sh" "$ns" "$ctx"; }

api_pod_ips() {
  kubectl get pods -n "$ns" --context "$ctx" -l app.kubernetes.io/name=tasks-api -o json |
    jq -r '[.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running") | .status.podIP] | join(",")'
}

wait_single_api_pod() {
  local n
  for _ in $(seq 1 60); do
    n=$(kubectl get pods -n "$ns" --context "$ctx" -l app.kubernetes.io/name=tasks-api --no-headers | wc -l)
    [ "$n" = 1 ] && return 0
    sleep 1
  done
  fail "sobrou mais de um pod da API antes da rotação"
}

drop_old_sessions() {
  psql_admin "select count(pg_terminate_backend(pid)) from pg_stat_activity where usename = 'tasks_app' and client_addr = '$1'" >/dev/null
}

rotate_once() {
  local scenario="$1" idx="$2" old revs before_count drop=0 old_ip
  [ "$scenario" = documented+drop ] && drop=1
  echo "== rotação: terraform, app-role.sh, restart$([ "$drop" = 1 ] && echo ", com as sessões da API derrubadas depois do app-role.sh")"
  wait_single_api_pod
  old_ip=$(api_pod_ips)
  old=$(secret_pw)
  login_ok "$old" || fail "controle: a senha atual do Secret não conectou como tasks_app ($(login_error))"
  before_count=$(psql_admin "select count(*) from tasks where title not like 'rotate-%'")
  revs=$(new_revisions "$idx")

  load_on
  sleep 3
  local t_tf t_tf_done t_role t_role_done t_restart t_done
  t_tf=$(now_ms)
  terraform_rotate "$revs"
  t_tf_done=$(now_ms)
  t_role=$(now_ms); apply_role; t_role_done=$(now_ms)
  [ "$drop" = 1 ] && drop_old_sessions "$old_ip"
  t_restart=$(now_ms); restart_api; wait_api
  t_done=$(now_ms)
  sleep 3
  load_off

  echo "linha do tempo em s desde o início do ensaio: terraform +$(rel "$t_tf")..+$(rel "$t_tf_done"), app-role +$(rel "$t_role")..+$(rel "$t_role_done"), restart +$(rel "$t_restart"), rollout pronto +$(rel "$t_done")"

  login_ok "$(secret_pw)" || fail "a senha nova do Secret não conectou como tasks_app ($(login_error))"
  echo "senha nova do Secret: conecta como tasks_app"
  if login_ok "$old"; then fail "a senha antiga ainda conecta como tasks_app"; fi
  echo "senha antiga: recusada ($(login_error))"
  old=""

  local ips mine
  ips=$(api_pod_ips)
  mine=0
  for _ in $(seq 1 15); do
    mine=$(psql_admin "select count(*) from pg_stat_activity where datname = 'tasks' and usename = 'tasks_app' and client_addr = any(string_to_array('$ips', ',')::inet[])")
    [ "$mine" -ge 1 ] && break
    sleep 1
  done
  echo "conexões do tasks_app vindas do pod novo ($ips): $mine"
  [ "$mine" -ge 1 ] || fail "o pod novo da API não conectou como tasks_app"
  case ",$ips," in
    *",$old_ip,"*) fail "o pod da API não foi recriado depois da rotação" ;;
  esac

  local lost kept
  cat "$work"/write[0-9]*.log | awk '$2 == 201 { print $3 }' | sort >"$work/acked"
  psql_admin "select id from tasks where title like '$tag-%'" | sort >"$work/persisted"
  lost=$(comm -23 "$work/acked" "$work/persisted" | wc -l)
  kept=$(psql_admin "select count(*) from tasks where title not like 'rotate-%'")
  echo "gravações confirmadas com 201: $(wc -l <"$work/acked"); ausentes no banco: $lost; tarefas anteriores: $before_count antes, $kept depois"
  [ -s "$work/acked" ] || fail "nenhuma gravação foi aceita durante a rotação"
  [ "$lost" = 0 ] || fail "tarefas confirmadas pela API sumiram"
  [ "$kept" = "$before_count" ] || fail "tarefas anteriores à rotação mudaram de $before_count para $kept"

  local rn rg wn wg
  read -r rn rg < <(gap "$work/ready.log" 200)
  cat "$work"/write[0-9]*.log | sort -n >"$work/merged.log"
  read -r wn wg < <(gap "$work/merged.log" 201)
  echo "GET /ready a cada 100 ms: $(wc -l <"$work/ready.log") respostas, $rn falhas, maior janela contínua de falha $rg ms"
  echo "POST /tasks, $writers clientes com pausa de ${pause}s: $(wc -l <"$work/merged.log") pedidos, $wn falhas, maior janela contínua de falha $wg ms"
  if [ "$drop" = 1 ]; then
    [ "$rg" -le "$max_gap_ms" ] || fail "a API ficou $rg ms sem responder em /ready, limite $max_gap_ms ms"
    [ "$wg" -le "$max_gap_ms" ] || fail "a API ficou $wg ms sem aceitar gravação, limite $max_gap_ms ms"
  else
    [ "$rn" = 0 ] || fail "rotação sem reconexão forçada teve $rn falhas em /ready"
    [ "$wn" = 0 ] || fail "rotação sem reconexão forçada teve $wn falhas em POST /tasks"
  fi
}

kubectl get deployment tasks-api -n "$ns" --context "$ctx" >/dev/null
i=0
for order in $orders; do
  i=$((i + 1))
  rotate_once "$order" "$i"
done

elapsed=$(( ($(now_ms) - start_ms) / 1000 ))
echo "ensaio de rotação: ${elapsed}s (limite ${budget_s}s)"
[ "$elapsed" -le "$budget_s" ] || fail "o ensaio levou ${elapsed}s, acima de ${budget_s}s"
