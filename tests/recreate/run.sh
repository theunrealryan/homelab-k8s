#!/usr/bin/env bash
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "recusado: o ensaio apaga o cluster homelab com os volumes e só roda no runner do CI" >&2
  exit 2
fi

old_image="${OLD_K3S_IMAGE:?defina OLD_K3S_IMAGE com a imagem do K3s de antes da recriação}"
fault="${FAULT:-none}"
old_state="${OLD_STATE:-moved}"
revision="${SYNC_REVISION:?defina SYNC_REVISION com o commit que o prod sincroniza}"
rows=15
ctx=k3d-homelab
namespaces=(tasks-dev tasks-prod)
declare -A host=([tasks-dev]=tasks.dev.localhost [tasks-prod]=tasks.localhost)
declare -A dump=() next_id=()
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
offsite="$work/offsite"
elsewhere="$work/outra-maquina"
mkdir -p "$offsite" "$elsewhere" "$work/state-antes-de-recriar"
export OFFSITE_DIR="$offsite" AGE_RECIPIENTS_FILE="$work/age-recipient.txt" WAIT_MINUTES=0

case "$fault" in none | skip-restore | swapped-dumps) ;; *) echo "FAULT desconhecido: $fault" >&2; exit 2 ;; esac
case "$old_state" in moved | kept) ;; *) echo "OLD_STATE desconhecido: $old_state" >&2; exit 2 ;; esac

fail() { echo "FALHOU: $*" >&2; exit 1; }

report="$work/tempos.md"
printf '| Etapa | Tempo |\n| --- | --- |\n' >"$report"
current=""
step() {
  local now
  now=$(date +%s)
  if [ -n "$current" ]; then echo "| $current | $((now - step_start)) s |" >>"$report"; fi
  current="$1"
  step_start=$now
  echo "=== $current"
}

pg() { kubectl exec -n "$1" postgres-0 -c postgres --context "$ctx" -- psql -X -U postgres -d tasks -v ON_ERROR_STOP=1 -tAqc "$2"; }

snapshot() {
  pg "$1" "copy (select * from tasks order by id) to stdout"
  pg "$1" "select 'sequência', last_value, is_called from tasks_id_seq"
  pg "$1" "select * from schema_migrations order by version"
}

rows_in_dump() {
  kubectl exec -i -n "$1" postgres-0 -c postgres --context "$ctx" -- pg_restore --data-only --table=tasks -f - <"$2" |
    sed -n '/^COPY public.tasks /,/^\\\.$/{//!p}' | sort
}

api() {
  local ns=$1 path=$2
  shift 2
  curl -fsS --max-time 10 --cacert "$work/ca.crt" --resolve "${host[$ns]}:8443:127.0.0.1" \
    -H 'Content-Type: application/json' "$@" "https://${host[$ns]}:8443$path"
}

read_ca() {
  kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$work/ca.crt"
  openssl x509 -in "$work/ca.crt" -noout -fingerprint -sha256
}

seed() {
  local ns=$1 missing id="" i
  missing=$((rows - $(pg "$ns" "select count(*) from tasks")))
  [ "$missing" -ge 5 ] || fail "$ns já tem tarefas demais para receber os dados do ensaio"
  for i in $(seq 1 "$((missing + 2))"); do
    id=$(jq -nc --arg t "ensaio $ns $i: ação \"entre aspas\" \\ 'simples' 日本" '{title: $t}' | api "$ns" /tasks -d @- | jq -r .id)
    if [ "$((i % 3))" -eq 0 ]; then api "$ns" "/tasks/$id" -X PUT -d '{"done":true}' >/dev/null; fi
  done
  api "$ns" "/tasks/$id" -X DELETE
  api "$ns" "/tasks/$((id - 1))" -X DELETE
  next_id[$ns]=$((id + 1))
}

job_done() {
  local ns=$1 name=$2 state=""
  for _ in $(seq 1 60); do
    state=$(kubectl get job "$name" -n "$ns" --context "$ctx" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')
    case "$state" in *Complete* | *Failed*) break ;; esac
    sleep 5
  done
  kubectl logs "job/$name" -n "$ns" --context "$ctx" | grep 'restore verified' || true
  case "$state" in *Complete*) ;; *) fail "job $name em $ns terminou com '$state'" ;; esac
}

expect_version() {
  local want=$1 got
  got=$(kubectl get nodes --context "$ctx" -o jsonpath='{range .items[*]}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' | sort -u)
  [ "$got" = "$want" ] || fail "nós em $got, esperado $want"
  echo "3 nós em $got"
}

image_version() { sed -E 's/^.*:(v[0-9.]+)-(k3s[0-9]+)@.*$/\1+\2/' <<<"$1"; }

new_image=$(sed -n 's/^image: //p' cluster/k3d.yaml)
[ "$old_image" != "$new_image" ] || fail "OLD_K3S_IMAGE é a mesma imagem do cluster/k3d.yaml"

step "Cluster antigo pelo bootstrap.sh"
sed -i "s|^image: .*|image: $old_image|" cluster/k3d.yaml
bash scripts/bootstrap.sh
git checkout -- cluster/k3d.yaml
expect_version "$(image_version "$old_image")"
old_ca=$(read_ca)

step "Dados no dev e no prod pela API"
age-keygen -o "$work/age-identity.txt" 2>/dev/null
age-keygen -y "$work/age-identity.txt" >"$AGE_RECIPIENTS_FILE"
mv "$work/age-identity.txt" "$elsewhere/"
for ns in "${namespaces[@]}"; do seed "$ns"; done

step "Baixar a imagem nova do K3s"
docker pull -q "$new_image"

frozen=$(date +%s)
step "Parar as duas APIs"
for ns in "${namespaces[@]}"; do
  kubectl scale deploy/tasks-api --replicas=0 -n "$ns" --context "$ctx"
  kubectl wait --for=delete pod -l app.kubernetes.io/name=tasks-api -n "$ns" --context "$ctx" --timeout=90s
  snapshot "$ns" >"$work/$ns.antes"
  [ "$(pg "$ns" "select count(*) from tasks")" -eq "$rows" ] || fail "$ns não ficou com $rows tarefas"
  echo "--- $ns antes"
  cat "$work/$ns.antes"
done
cmp -s "$work/tasks-dev.antes" "$work/tasks-prod.antes" && fail "dev e prod têm os mesmos dados; um dump trocado passaria"

step "Backup do CronJob e cópia cifrada"
for ns in "${namespaces[@]}"; do
  kubectl create job antes-de-recriar --from=cronjob/postgres-backup -n "$ns" --context "$ctx"
  job_done "$ns" antes-de-recriar
done
bash scripts/offsite-backup.sh

step "Conferir a cópia com a chave de fora"
for ns in "${namespaces[@]}"; do
  copy=$(find "$offsite/$ns" -name 'tasks-*.dump.age' | sort | tail -n 1)
  dump[$ns]="$work/$ns.dump"
  age -d -i "$elsewhere/age-identity.txt" -o "${dump[$ns]}" "$copy"
  diff <(rows_in_dump "$ns" "${dump[$ns]}") <(pg "$ns" "copy tasks to stdout" | sort) || fail "a cópia de $ns não tem os dados do banco"
  [ "$(rows_in_dump "$ns" "${dump[$ns]}" | wc -l)" -eq "$rows" ] || fail "a cópia de $ns não tem $rows tarefas"
  echo "$ns: $(basename "$copy") decifrado, com as $rows tarefas do banco"
done
age -d -i "$elsewhere/age-identity.txt" "$(find "$offsite/terraform" -name '*.age')" | cmp - infra/terraform/terraform.tfstate
echo "state do Terraform decifrado, igual ao original"

step "Apagar o cluster"
mapfile -t containers < <(docker ps -aq --filter label=k3d.cluster=homelab)
volumes=$(docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{"\n"}}{{end}}{{end}}' "${containers[@]}" | grep . | sort -u)
kubectl get pv --context "$ctx" -o custom-columns=PVC:.spec.claimRef.name,NS:.spec.claimRef.namespace,POLITICA:.spec.persistentVolumeReclaimPolicy
k3d cluster delete homelab
left=$(docker volume ls -q | grep -xF "$volumes" || true)
[ -z "$left" ] || fail "sobraram volumes do cluster apagado: $left"
echo "$(wc -l <<<"$volumes") volumes do Docker apagados junto com o cluster, os dos PVs com Retain também"
if [ "$old_state" = moved ]; then mv infra/terraform/terraform.tfstate* "$work/state-antes-de-recriar/"; fi

step "Cluster novo pelo bootstrap.sh"
bash scripts/bootstrap.sh
expect_version "$(image_version "$new_image")"
new_ca=$(read_ca)
[ "$new_ca" != "$old_ca" ] || fail "a CA local não mudou"
echo "CA antiga: $old_ca"
echo "CA nova:   $new_ca"
if docker exec k3d-homelab-server-0 sh -c 'test -e /var/lib/node-exporter/textfile/offsite_backup.prom'; then
  fail "a métrica da cópia externa sobreviveu à recriação"
fi
for ns in "${namespaces[@]}"; do
  if snapshot "$ns" | cmp -s - "$work/$ns.antes"; then fail "$ns já tem os dados antes do restore; a comparação não prova nada"; fi
done

step "Restaurar os dois namespaces"
if [ "$fault" = swapped-dumps ]; then
  kept=${dump[tasks-dev]}
  dump[tasks-dev]=${dump[tasks-prod]}
  dump[tasks-prod]=$kept
fi
if [ "$fault" != skip-restore ]; then
  for ns in "${namespaces[@]}"; do CONFIRM="$ns" bash scripts/restore.sh "$ns" "${dump[$ns]}" "$ctx"; done
fi
for ns in "${namespaces[@]}"; do
  until api "$ns" /ready >/dev/null; do
    [ "$(($(date +%s) - step_start))" -lt 180 ] || fail "$ns não respondeu /ready pelo Traefik"
    sleep 1
  done
done
down=$(($(date +%s) - frozen))

step "Comparar com os dados de antes"
differs=""
for ns in "${namespaces[@]}"; do
  snapshot "$ns" >"$work/$ns.depois"
  echo "$ns: $(pg "$ns" "select count(*) from tasks") tarefas"
  if diff -u "$work/$ns.antes" "$work/$ns.depois"; then
    echo "$ns: linhas, sequência e migrations iguais às de antes"
  else
    differs+=" $ns"
  fi
done
[ -z "$differs" ] || fail "os dados não voltaram em:$differs"

step "Escrever pela API"
for ns in "${namespaces[@]}"; do
  id=$(api "$ns" /tasks -d '{"title":"depois da recriação"}' | jq -r .id)
  [ "$id" = "${next_id[$ns]}" ] || fail "$ns criou a tarefa $id, esperado ${next_id[$ns]}"
  api "$ns" "/tasks/$id" -X PUT -d '{"done":true}' >/dev/null
  roles=$(pg "$ns" "select string_agg(distinct usename, ',') from pg_stat_activity where datname = 'tasks' and backend_type = 'client backend' and pid <> pg_backend_pid()")
  [ "$roles" = tasks_app ] || fail "$ns tem conexões de '$roles', esperado só tasks_app"
  echo "$ns: tarefa $id criada e alterada, API conectada só como $roles"
  bash scripts/smoke.sh https://127.0.0.1:8443 "${host[$ns]}" "$work/ca.crt"
done

step "Backup disparado pelo agendador e cópia externa"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for ns in "${namespaces[@]}"; do
  kubectl patch cronjob postgres-backup -n "$ns" --context "$ctx" -p '{"spec":{"schedule":"* * * * *"}}'
done
for ns in "${namespaces[@]}"; do
  job=""
  for _ in $(seq 1 36); do
    job=$(kubectl get jobs -n "$ns" --context "$ctx" -o json | jq -r --arg since "$since" '
      [.items[] | select(.metadata.annotations["batch.kubernetes.io/cronjob-scheduled-timestamp"] and .metadata.creationTimestamp >= $since) | .metadata.name] | first // empty')
    [ -z "$job" ] || break
    sleep 5
  done
  [ -n "$job" ] || fail "o agendador não criou nenhum job em $ns"
  kubectl patch cronjob postgres-backup -n "$ns" --context "$ctx" -p '{"spec":{"schedule":"0 21 * * *"}}'
  echo "$ns: $job"
  job_done "$ns" "$job"
done
bash scripts/offsite-backup.sh
MSYS_NO_PATHCONV=1 docker exec k3d-homelab-server-0 cat /var/lib/node-exporter/textfile/offsite_backup.prom

step "prod-preflight.sh e post-reboot.sh"
bash scripts/prod-preflight.sh "$revision" "$ctx" data-postgres-0,postgres-backups
for try in $(seq 1 20); do
  if bash scripts/post-reboot.sh "$ctx"; then break; fi
  [ "$try" -lt 20 ] || fail "o post-reboot.sh não saiu com 0"
  sleep 15
done

step "fim"
echo "| **APIs fora do ar, da parada ao fim do restore** | $down s |" >>"$report"
cat "$report"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$report" >>"$GITHUB_STEP_SUMMARY"; fi
