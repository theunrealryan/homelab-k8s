#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin" "$work/scripts" "$work/infra/terraform"
cp "$repo/scripts/restore.sh" "$repo/scripts/offsite-backup.sh" "$work/scripts/"
cp "$repo/scripts/backup.sh" "$work/scripts/"
printf '#!/usr/bin/env bash\nexit 0\n' >"$work/scripts/app-role.sh"

cat >"$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >>"$STUB_LOG"
if [ "${STUB_HANG:-}" = kubectl ]; then exec "$REAL_SLEEP" 600; fi
if [ "$(grep -c '^kubectl ' "$STUB_LOG")" -le "${STUB_API_DOWN:-0}" ]; then exit 1; fi
case "$*" in
  *"pg_restore -f -"*) cat >/dev/null; echo "COPY public.tasks (id) FROM stdin;" ;;
  *"pg_restore -U postgres"*) cat >/dev/null ;;
  *"pg_dump -U postgres"*) echo dump ;;
  *psql*) echo 3 ;;
  *"get deploy tasks-api"*) printf '%s' "$STUB_REPLICAS" ;;
  *"get secret postgres-api"*) echo secret/postgres-api ;;
  *"get pvc"*) echo "pv-$5" ;;
  *nodeSelectorTerms*) echo node-1 ;;
  *spec.local.path*) echo "/data/$3" ;;
esac
exit 0
EOF

cat >"$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$STUB_LOG"
if [ "${STUB_HANG:-}" = docker ] || [ "${STUB_HANG:-}" = "docker-$1" ]; then exec "$REAL_SLEEP" 600; fi
case "$1" in
  exec)
    if [ "$2" = "-i" ]; then cat >/dev/null; exit 0; fi
    echo tasks-20260101T000000Z.dump
    if [ -n "${STUB_RECENT:-}" ] && [ "$5" != "/data/pv-${STUB_LATE_NS:-}" ] && [ "$(grep -c '^docker exec node-1 ls' "$STUB_LOG")" -gt "${STUB_RECENT_AFTER:-0}" ]; then
      echo "$STUB_RECENT"
    fi
    ;;
  cp)
    f="${2##*/}"
    if [ "$f" = "${STUB_EMPTY:-}" ]; then : >"${@: -1}/$f"; else echo dump >"${@: -1}/$f"; fi
    ;;
esac
exit 0
EOF

cat >"$work/bin/age" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 1 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -R) shift 2 ;;
    *) break ;;
  esac
done
cp "$1" "$out"
EOF
printf '#!/usr/bin/env bash\necho "sleep $*" >>"$STUB_LOG"\n' >"$work/bin/sleep"
cat >"$work/bin/date" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  +%s | "-u +%s") echo "$((STUB_NOW + $(grep -c '^sleep ' "$STUB_LOG") * ${STUB_STEP:-15}))" ;;
  *) exec "$REAL_DATE" "$@" ;;
esac
EOF
cat >"$work/bin/rm" <<'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_RM_FAILS:-}" ] && [[ "$*" == *"$STUB_RM_FAILS"* ]]; then exit 1; fi
exec "$REAL_RM" "$@"
EOF
REAL_SLEEP=$(command -v sleep)
REAL_DATE=$(command -v date)
REAL_RM=$(command -v rm)
STUB_NOW=$(date -u -d 2026-12-25T00:30:00Z +%s)
export REAL_SLEEP REAL_DATE REAL_RM STUB_NOW
chmod +x "$work/bin/"*
printf 'age1stub\n' >"$work/recipient.txt"
echo dump >"$work/restore.dump"

rc=0
log="$work/calls.log"
export STUB_LOG="$log"

verdict() {
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: esperado $2, obtido $3"; fails=$((fails + 1)); fi
}

run_restore() {
  : >"$log"
  rc=0
  local extra=()
  if [ -n "${2:-}" ]; then extra=(REPLICAS="$2"); fi
  env -u REPLICAS PATH="$work/bin:$PATH" BACKUP_DIR="$work/dumps" STUB_REPLICAS="$1" "${extra[@]}" \
    bash "$work/scripts/restore.sh" tasks-dev "$work/restore.dump" ctx >"$work/out.txt" 2>&1 || rc=$?
}

scale_calls() { grep -c ' scale ' "$log" || true; }

run_restore 2
verdict "restore com 2 réplicas termina com 0" 0 "$rc"
verdict "restore com 2 réplicas escala duas vezes" 2 "$(scale_calls)"
verdict "restore com 2 réplicas devolve 2" 1 "$(grep -c 'scale deploy/tasks-api --replicas=2' "$log" || true)"

run_restore 0
verdict "restore com 0 réplicas aborta" 1 "$rc"
verdict "restore com 0 réplicas não escala nada" 0 "$(scale_calls)"
verdict "restore com 0 réplicas não chama o pg_restore de verdade" 0 "$(grep -c 'pg_restore -U postgres' "$log" || true)"

run_restore 0 3
verdict "restore com 0 réplicas e REPLICAS=3 termina com 0" 0 "$rc"
verdict "restore com 0 réplicas e REPLICAS=3 devolve 3" 1 "$(grep -c 'scale deploy/tasks-api --replicas=3' "$log" || true)"

run_restore 2 4
verdict "REPLICAS=4 vale mais que as 2 réplicas lidas" 1 "$(grep -c 'scale deploy/tasks-api --replicas=4' "$log" || true)"

run_restore 2 abc
verdict "REPLICAS inválido aborta" 1 "$rc"
verdict "REPLICAS inválido não escala nada" 0 "$(scale_calls)"

run_restore 0 0
verdict "REPLICAS=0 aborta" 1 "$rc"

cluster_keep=$(grep -A1 'name: KEEP$' "$repo/k8s/base/postgres-backup.yaml" | sed -n 's/.*value: "\([0-9]*\)"$/\1/p')
offsite_keep=$(sed -n 's/^keep="${OFFSITE_KEEP:-\([0-9]*\)}"$/\1/p' "$repo/scripts/offsite-backup.sh")
verdict "a cópia externa guarda pelo menos os dumps do cluster (${cluster_keep:-?} e ${offsite_keep:-?})" 1 "$([ "${offsite_keep:-0}" -ge "${cluster_keep:-9999}" ] && echo 1 || echo 0)"

state="$work/infra/terraform/terraform.tfstate"

namespaces=tasks-dev
run_offsite() {
  : >"$log"
  rc=0
  dest="$work/off"
  rm -rf "$dest"
  mkdir -p "$dest"
  env -u TF_STATE WAIT_MINUTES=0 "$@" PATH="$work/bin:$PATH" OFFSITE_DIR="$dest" AGE="$work/bin/age" \
    AGE_RECIPIENTS_FILE="$work/recipient.txt" STUB_REPLICAS=1 \
    bash "$work/scripts/offsite-backup.sh" $namespaces >"$work/out.txt" 2>&1 || rc=$?
}

metric_writes() { grep -c 'docker exec -i' "$log" || true; }
state_copies() { find "$dest/terraform" -name 'terraform-*.tfstate.age' 2>/dev/null | wc -l | tr -d ' '; }

rm -f "$state"
run_offsite
verdict "state ausente falha" 1 "$rc"
verdict "state ausente não grava last-success" 0 "$(test -e "$dest/last-success" && echo 1 || echo 0)"
verdict "state ausente não atualiza a métrica" 0 "$(metric_writes)"
verdict "state ausente registra a falha no log" 1 "$(grep -c 'falha no state do Terraform' "$dest/offsite-backup.log" || true)"

: >"$state"
run_offsite
verdict "state vazio falha" 1 "$rc"
verdict "state vazio não atualiza a métrica" 0 "$(metric_writes)"

run_offsite TF_STATE=
verdict "TF_STATE vazio desliga a cópia do state e termina com 0" 0 "$rc"
verdict "TF_STATE vazio não copia o state" 0 "$(state_copies)"
verdict "TF_STATE vazio ainda grava last-success" 1 "$(test -e "$dest/last-success" && echo 1 || echo 0)"
verdict "TF_STATE vazio atualiza a métrica" 1 "$(metric_writes)"

printf '{"version":4}\n' >"$state"
run_offsite
sum=$(sha256sum "$state" | cut -d' ' -f1)
verdict "state presente termina com 0" 0 "$rc"
verdict "state presente é copiado uma vez" 1 "$(state_copies)"
verdict "state presente grava o sha256" "$sum" "$(cut -d' ' -f1 "$dest/terraform/last.sha256" 2>/dev/null || true)"
verdict "state presente copia o dump" 1 "$(test -e "$dest/tasks-dev/tasks-20260101T000000Z.dump.age" && echo 1 || echo 0)"
verdict "state presente grava last-success" 1 "$(test -e "$dest/last-success" && echo 1 || echo 0)"
verdict "state presente atualiza a métrica" 1 "$(metric_writes)"

other="$work/other.tfstate"
printf '{"version":4}\n' >"$other"
rm -f "$state"
run_offsite TF_STATE="$other"
verdict "TF_STATE aponta para outro arquivo e copia" 1 "$(state_copies)"
verdict "TF_STATE aponta para outro arquivo e termina com 0" 0 "$rc"

recent=tasks-20261225T000005Z.dump
late_yesterday=tasks-20261224T013000Z.dump
has_copy() { test -e "$dest/tasks-dev/$1.age" && echo 1 || echo 0; }
sleeps() { grep -c '^sleep ' "$log" || true; }

run_offsite TF_STATE= WAIT_MINUTES=1 STUB_API_DOWN=2 STUB_RECENT="$recent" STUB_RECENT_AFTER=2
verdict "cluster ainda subindo: espera e termina com 0" 0 "$rc"
verdict "cluster ainda subindo: copia o dump que apareceu depois" 1 "$(has_copy "$recent")"
verdict "cluster ainda subindo: esperou 4 vezes" 4 "$(sleeps)"
verdict "cluster ainda subindo: registra a espera uma vez" 1 "$(grep -c 'esperando o dump do dia em tasks-dev' "$dest/offsite-backup.log" || true)"

run_offsite TF_STATE= WAIT_MINUTES=1 STUB_RECENT="$recent"
verdict "com dump recente não espera" 0 "$(sleeps)"

run_offsite TF_STATE= STUB_API_DOWN=1000
verdict "cluster fora até o fim da espera falha" 1 "$rc"
verdict "cluster fora até o fim da espera não atualiza a métrica" 0 "$(metric_writes)"

run_offsite TF_STATE=
verdict "sem dump recente até o fim da espera copia o que há" 1 "$(has_copy tasks-20260101T000000Z.dump)"
verdict "sem dump recente até o fim da espera termina com 0" 0 "$rc"

run_offsite TF_STATE= STUB_RECENT="$recent" STUB_EMPTY=tasks-20260101T000000Z.dump
verdict "dump vazio falha a rodada" 1 "$rc"
verdict "dump vazio não é copiado" 0 "$(has_copy tasks-20260101T000000Z.dump)"
verdict "dump vazio não impede a cópia do seguinte" 1 "$(has_copy "$recent")"
verdict "dump vazio aparece no log" 1 "$(grep -c 'falha ao copiar tasks-dev/tasks-20260101T000000Z.dump' "$dest/offsite-backup.log" || true)"
verdict "dump vazio não atualiza a métrica" 0 "$(metric_writes)"

run_offsite TF_STATE= WAIT_MINUTES=1 STUB_RECENT="$late_yesterday"
verdict "dump atrasado de ontem, com 23 h, não conta como o do dia" 4 "$(sleeps)"
verdict "sem o dump do dia o log diz isso" 1 "$(grep -c 'sem o dump do dia em tasks-dev' "$dest/offsite-backup.log" || true)"

run_offsite TF_STATE= WAIT_MINUTES= STUB_STEP=600 STUB_API_DOWN=1000
verdict "a espera padrão é de 60 min" 6 "$(sleeps)"

run_offsite TF_STATE= WAIT_MINUTES=1 STUB_API_DOWN=1
first_cp=$(grep -n '^docker cp ' "$log" | head -n 1 | cut -d: -f1)
last_sleep=$(grep -n '^sleep ' "$log" | tail -n 1 | cut -d: -f1)
verdict "cluster que volta sem o dump do dia: copia o que há sem esperar o prazo" 1 "$([ "${first_cp:-9999}" -lt "${last_sleep:-0}" ] && echo 1 || echo 0)"

namespaces="tasks-dev tasks-prod"
run_offsite TF_STATE= WAIT_MINUTES=1 STUB_RECENT="$recent" STUB_LATE_NS=tasks-dev
prod_cp=$(grep -n '^docker cp .*tasks-prod/'"$recent" "$log" | head -n 1 | cut -d: -f1)
first_sleep=$(grep -n '^sleep ' "$log" | head -n 1 | cut -d: -f1)
verdict "dev sem o dump do dia não segura a cópia do prod" 1 "$([ "${prod_cp:-9999}" -lt "${first_sleep:-0}" ] && echo 1 || echo 0)"
verdict "dump que já existia no dev é copiado antes da espera" 1 "$([ "$(grep -n '^docker cp .*tasks-dev/' "$log" | head -n 1 | cut -d: -f1)" -lt "${first_sleep:-0}" ] && echo 1 || echo 0)"
verdict "só o namespace atrasado aparece esperando" 1 "$(grep -c 'esperando o dump do dia' "$dest/offsite-backup.log" || true)"
namespaces=tasks-dev

for tool in kubectl docker docker-cp; do
  start=$SECONDS
  run_offsite TF_STATE= CMD_TIMEOUT=1 COPY_TIMEOUT=1 STUB_HANG="$tool"
  verdict "$tool travado falha a rodada" 1 "$rc"
  verdict "$tool travado não prende o script" 1 "$([ $((SECONDS - start)) -lt 60 ] && echo 1 || echo 0)"
done

run_offsite TF_STATE= OFFSITE_KEEP=1 STUB_RECENT="$recent" STUB_RM_FAILS=20260101T000000Z.dump.age
verdict "falha ao apagar cópia antiga falha a rodada" 1 "$rc"
verdict "falha ao apagar cópia antiga não atualiza a métrica" 0 "$(metric_writes)"

for value in abc 08 -1 12345678901234567890; do
  run_offsite TF_STATE= WAIT_MINUTES="$value"
  verdict "WAIT_MINUTES=$value é recusado com a mensagem" 1 "$(grep -c 'WAIT_MINUTES deve ser' "$work/out.txt" || true)"
done

mkdir -p "$work/bin-readable"
cat >"$work/bin-readable/age" <<'STUB'
#!/usr/bin/env bash
echo "age $*" >>"$STUB_LOG"
while [ "$#" -gt 1 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -R) recipient="$2"; shift 2 ;;
    *) break ;;
  esac
done
{ grep -m 1 '^age1' "$recipient" | tr -d '\r'; cat "$1"; } >"$out"
STUB
cat >"$work/bin-readable/docker" <<'STUB'
#!/usr/bin/env bash
if [ "$1 $2" = "exec -i" ]; then exec cat >"$STUB_METRICS"; fi
exec "$STUB_DOCKER" "$@"
STUB
chmod +x "$work/bin-readable/"*
export STUB_DOCKER="$work/bin/docker" STUB_METRICS="$work/metrics.prom"

dest="$work/readable"
key="$work/readable-recipient.txt"
readable_state="$work/readable.tfstate"
first=tasks-20260101T000000Z.dump
gone=tasks-20251231T000000Z.dump
state_name=terraform-20260101T000000Z.tfstate.age

run_again() {
  : >"$log"
  rc=0
  env WAIT_MINUTES=0 TF_STATE="$readable_state" STUB_RECENT="$recent" "$@" PATH="$work/bin-readable:$work/bin:$PATH" \
    OFFSITE_DIR="$dest" AGE="$work/bin-readable/age" AGE_RECIPIENTS_FILE="$key" \
    bash "$work/scripts/offsite-backup.sh" $namespaces >"$work/out.txt" 2>&1 || rc=$?
}
use_key() { printf '# chave\n%s\n' "$1" >"$key"; }
key_of() { head -n 1 "$dest/$1" 2>/dev/null || true; }
encryptions() { grep -c '^age ' "$log" || true; }
copies() { (cd "$dest" && find . -type f -name '*.age' | sort); }
contents() { (cd "$dest" && find . -type f -name '*.age' -exec sha256sum {} + | sort); }
logged() { grep -c "$1" "$dest/offsite-backup.log" || true; }
seed() {
  rm -rf "$dest"
  mkdir -p "$dest/tasks-dev" "$dest/terraform"
  use_key age1velha
  printf '{"version":4}\n' >"$readable_state"
  printf 'age1velha\ndump\n' | tee "$dest/tasks-dev/$gone.age" "$dest/tasks-dev/$first.age" >"$dest/tasks-dev/$recent.age"
  { echo age1velha; cat "$readable_state"; } >"$dest/terraform/$state_name"
  echo "$(sha256sum "$readable_state" | cut -d' ' -f1) $state_name" >"$dest/terraform/last.sha256"
}
fingerprint_of() { printf '%s\n' "$1" | sha256sum | cut -c1-8; }

seed
before=$(contents)
run_again
verdict "primeira rodada sem impressão da chave termina com 0" 0 "$rc"
verdict "primeira rodada sem impressão da chave não cifra nada" 0 "$(encryptions)"
verdict "primeira rodada sem impressão da chave não muda nenhuma cópia" "$before" "$(contents)"
verdict "primeira rodada avisa que tomou as cópias como da chave atual" 2 "$(logged 'sem impressão da chave')"
run_again
verdict "segunda rodada não cifra nada" 0 "$(encryptions)"
verdict "segunda rodada não repete o aviso" 2 "$(logged 'sem impressão da chave')"
printf '# outro comentário\r\n\r\nage1velha\r\n' >"$key"
run_again
verdict "comentário e fim de linha da chave pública não contam como troca" 0 "$(encryptions)"
printf 'age1velha\nage1velha\n' >"$key"
run_again
verdict "chave pública repetida no arquivo não conta como troca" 0 "$(encryptions)"

seed
before=$(copies)
run_again KEEP=1
verdict "KEEP=1, que o pitr-restore.sh usa para manter o pod, não apaga nenhuma cópia externa" "0 $before" "$rc $(copies)"
run_again OFFSITE_KEEP=1
verdict "OFFSITE_KEEP=1 deixa só a cópia mais nova" "./tasks-dev/$recent.age ./terraform/$state_name" "$(copies | xargs)"

seed
run_again
: >"$dest/tasks-dev/$first.age"
: >"$dest/terraform/$state_name"
run_again
verdict "cópias com 0 byte: a rodada termina com 0" 0 "$rc"
verdict "cópia do dump com 0 byte é refeita" age1velha "$(key_of "tasks-dev/$first.age")"
verdict "cópia do state com 0 byte é refeita" age1velha "$(key_of "terraform/$state_name")"
verdict "cópias com 0 byte: só as duas são cifradas de novo" 2 "$(encryptions)"

cp "$dest/terraform/$state_name" "$dest/terraform/terraform-20251231T000000Z.tfstate.age"
rm -f "$dest/terraform/$state_name"
run_again
verdict "cópia do state que sumiu é refeita mesmo com outra mais antiga na pasta" age1velha "$(key_of "terraform/$state_name")"

seed
: >"$dest/terraform/$state_name"
run_again
verdict "primeira rodada refaz a cópia do state que está com 0 byte" age1velha "$(key_of "terraform/$state_name")"

seed
cut -d' ' -f1 "$dest/terraform/last.sha256" >"$work/last-without-name"
mv "$work/last-without-name" "$dest/terraform/last.sha256"
run_again
verdict "last.sha256 sem o nome da cópia faz o state ser cifrado uma vez" 1 "$(encryptions)"
run_again
verdict "depois disso o state não é cifrado de novo" 0 "$(encryptions)"

seed
: >"$dest/tasks-dev/$recent.age"
run_again STUB_RECENT=
verdict "métrica ignora a cópia com 0 byte" "$(date -u -d 2026-01-01T00:00:00Z +%s)" "$(sed -n 's/^homelab_offsite_backup_newest.*} //p' "$STUB_METRICS")"

seed
: >"$dest/tasks-dev/tasks-20251230T000000Z.dump.age"
run_again
before=$(copies)
use_key age1nova
run_again
verdict "troca da chave termina com 0" 0 "$rc"
verdict "troca da chave recifra o dump antigo que está na origem" age1nova "$(key_of "tasks-dev/$first.age")"
verdict "troca da chave recifra o dump do dia" age1nova "$(key_of "tasks-dev/$recent.age")"
verdict "troca da chave recifra o state" age1nova "$(key_of "terraform/$state_name")"
verdict "troca da chave não toca no dump que saiu da origem" age1velha "$(key_of "tasks-dev/$gone.age")"
verdict "troca da chave não cria nem apaga cópias" "$before" "$(copies)"
old=chave-$(fingerprint_of age1velha)
verdict "troca da chave guarda o dump antigo com a chave antiga" age1velha "$(key_of "tasks-dev/$first.age.$old")"
verdict "troca da chave guarda o dump do dia com a chave antiga" age1velha "$(key_of "tasks-dev/$recent.age.$old")"
verdict "troca da chave guarda o state com a chave antiga" age1velha "$(key_of "terraform/$state_name.$old")"
verdict "troca da chave avisa das cópias guardadas" 1 "$(logged 'tasks-dev: 2 cópia(s) da chave antiga guardada(s)')"
verdict "troca da chave avisa quantas cópias ficaram com a antiga" 1 "$(logged 'tasks-dev: 1 cópia(s) fora da origem')"
verdict "troca da chave não avisa do state, que não tem cópia antiga" 0 "$(logged 'terraform: .* fora da origem')"
run_again
verdict "rodada depois da troca não cifra nada" 0 "$(encryptions)"
run_again OFFSITE_KEEP=1
verdict "a retenção não apaga as cópias guardadas" "age1velha age1velha" "$(key_of "tasks-dev/$first.age.$old") $(key_of "tasks-dev/$recent.age.$old")"
seed
run_again
use_key age1nova
run_again

use_key age1terceira
run_again STUB_EMPTY="$first"
verdict "troca da chave com falha num dump termina com 1" 1 "$rc"
use_key age1nova
run_again
verdict "troca interrompida e desfeita não deixa cópia com a chave abandonada" "age1nova age1nova" "$(key_of "tasks-dev/$first.age") $(key_of "tasks-dev/$recent.age")"

use_key age1terceira
run_again STUB_EMPTY="$first"
run_again
verdict "troca interrompida termina na rodada seguinte" age1terceira "$(key_of "tasks-dev/$first.age")"
old=chave-$(fingerprint_of age1nova)
verdict "troca interrompida guarda cada cópia com a chave anterior" "age1nova age1nova" "$(key_of "tasks-dev/$first.age.$old") $(key_of "tasks-dev/$recent.age.$old")"

: >"$dest/tasks-dev/recipient.sha256"
run_again
verdict "impressão com 0 byte recifra os dumps da origem" 2 "$(encryptions)"

rm -f "$dest/tasks-dev/recipient.sha256"
mkdir "$dest/tasks-dev/recipient.sha256"
run_again
verdict "impressão que não abre falha a rodada" 1 "$rc"
verdict "impressão que não abre não cifra nada" 0 "$(encryptions)"
verdict "impressão que não abre não conta como troca" 0 "$(grep -c 'a chave age mudou' "$work/out.txt" || true)"

namespaces="tasks-dev tasks-prod"
seed
run_again
use_key age1nova
namespaces=tasks-dev
run_again
namespaces="tasks-dev tasks-prod"
run_again
verdict "troca da chave feita só no dev ainda alcança o prod na rodada seguinte" age1nova "$(key_of "tasks-prod/$first.age")"
namespaces=tasks-dev

rs="$work/restore-safety"
mkdir -p "$rs/bin" "$rs/scripts"
cp "$repo/scripts/restore.sh" "$repo/scripts/backup.sh" "$repo/scripts/pitr-restore.sh" "$rs/scripts/"
cat >"$rs/scripts/app-role.sh" <<'EOF'
#!/usr/bin/env bash
echo app-role >>"$STUB_LOG"
if [ "${STUB_ROLE:-}" = hung ]; then exec "$REAL_SLEEP" 40; fi
if [ "${STUB_SIGNAL_AT:-}" = app-role ] && [ "$(grep -c '^app-role' "$STUB_LOG")" -eq 1 ]; then kill -s "$STUB_SIGNAL" "$PPID"; fi
EOF
cat >"$rs/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >>"$STUB_LOG"
interrupt() {
  if [ "${STUB_SIGNAL_AT:-}" = "$1" ]; then kill -s "$STUB_SIGNAL" "$(cat "$STUB_OID.pid")"; fi
}
dump_as() {
  case "${STUB_DUMP:-ok}" in
    ok) echo "$1" ;;
    cut) echo cortado ;;
    *) echo "$1"; exit 1 ;;
  esac
}
gone() { [ "${STUB_RESTORE:-}" = pod-gone ] && grep -q 'pg_restore -U postgres' "$STUB_LOG"; }
case "$*" in
  *"scale deploy/tasks-api --replicas=0"*) echo "$PPID" >"$STUB_OID.pid" ;;
  *"wait --for=delete"*) [ -z "${STUB_LEFT:-}" ] || exit 1 ;;
  *"get pod -l app.kubernetes.io/name=tasks-api"*) echo "${STUB_LEFT:-}" ;;
  *"create --dry-run=server"*)
    cat >"$STUB_OID.pod"
    if [ -n "${STUB_ADMISSION:-}" ]; then echo "$STUB_ADMISSION" >&2; exit 1; fi
    ;;
  *"get deploy tasks-api"*spec.template.spec*) printf '{"containers":[]}' ;;
  *"apply "*) cat >"$STUB_OID.yaml" ;;
  *"cat /tmp/warnings"*) echo "${STUB_GAP:-}" ;;
  *statefulset*volumes*) echo wal-scripts ;;
  *statefulset*.image*) echo image ;;
  *"statefulset postgres"*) echo "postgres wal-archiver" ;;
  *"pod postgres-pitr -o name"*) exit 1 ;;
  *"pod postgres-pitr -o jsonpath"*) echo "Running True" ;;
  *system_identifier*) echo 111 ;;
  *"pg_dump -Fc"*) dump_as novo ;;
  *"pg_dump -U postgres"*) dump_as estado-atual ;;
  *"pg_restore -f -"*)
    source=$(cat)
    [[ $source == *sem-tabela* || $* == *">/dev/null"* ]] || echo "COPY public.tasks (id) FROM stdin;"
    [[ $source != *cortado* ]] || exit 1
    ;;
  *"pg_restore -U postgres"*)
    cat >/dev/null
    interrupt restore
    case "${STUB_RESTORE:-ok}" in
      ok) echo 200 >"$STUB_OID" ;;
      committed) echo 200 >"$STUB_OID"; exit 137 ;;
      *) exit 137 ;;
    esac
    ;;
  *pg_stat_activity*)
    if gone; then exit 1; fi
    interrupt check
    case "${STUB_RESTORE:-ok}" in
      hung) echo 1 ;;
      mute) echo "sleep da consulta" >>"$STUB_LOG"; exit 124 ;;
      commits-later)
        if [ "$(grep -c pg_stat_activity "$STUB_LOG")" -le 2 ]; then echo 1; else echo 200 >"$STUB_OID"; echo 0; fi
        ;;
      *) echo 0 ;;
    esac
    ;;
  *to_regclass*) if gone; then exit 1; fi; cat "$STUB_OID" ;;
  *psql*) echo 3 ;;
  *"get deploy tasks-api"*) printf '%s' "${STUB_REPLICAS:-2}" ;;
esac
exit 0
EOF
chmod +x "$rs/bin/kubectl"

run_safe_restore() {
  : >"$log"
  rc=0
  rm -rf "$rs/dumps"
  mkdir -p "$rs/dumps"
  for n in $(seq 10 40); do echo "dump $n" >"$rs/dumps/tasks-dev-202601$n-210000.dump"; done
  [ -z "${source_dump:-}" ] || echo "$source_dump" >"$rs/dumps/tasks-dev-20260110-210000.dump"
  echo "${start_oid:-100}" >"$rs/oid"
  took=$SECONDS
  env -u REPLICAS -u SKIP_SAFETY_DUMP "$@" PATH="$rs/bin:$work/bin:$PATH" STUB_OID="$rs/oid" BACKUP_DIR="$rs/dumps" \
    ${limit:+timeout "$limit"} bash "$rs/scripts/restore.sh" "${ns:-tasks-dev}" "$rs/dumps/tasks-dev-20260110-210000.dump" ctx >"$rs/out.txt" 2>&1 || rc=$?
  took=$((SECONDS - took))
}
said() { grep -cE "$1" "$rs/out.txt" || true; }
called() { grep -cE "$1" "$log" || true; }
in_order() {
  local previous=0 current
  for pattern in "$@"; do
    current=$(grep -nE "$pattern" "$log" | head -n 1 | cut -d: -f1 || true)
    [ "${current:-0}" -gt "$previous" ] || { echo 0; return; }
    previous=$current
  done
  echo 1
}
dumps_with() { { grep -l "$1" "$rs/dumps/"*.dump || true; } | wc -l | tr -d ' '; }

run_safe_restore
verdict "restore com dump de segurança termina com 0" 0 "$rc"
verdict "o dump de segurança sai com a API parada e antes do --clean" 1 "$(in_order 'scale .*--replicas=0' 'wait --for=delete' 'pg_dump -U postgres' 'pg_restore -U postgres .*--clean .*--single-transaction')"
verdict "o estado anterior fica guardado" 1 "$(dumps_with '^estado-atual$')"
verdict "o dump de segurança não apaga nenhum dos 31 dumps que já existiam" 31 "$(dumps_with '^dump ')"
verdict "o dump restaurado continua igual" "dump 10" "$(cat "$rs/dumps/tasks-dev-20260110-210000.dump")"

verdict "o pod de teste leva o spec do Deployment e sai antes de parar a API" "1 1" "$(grep -c '"spec":{"containers":\[\]}}' "$rs/oid.pod" || true) $(in_order 'create --dry-run=server' 'scale .*--replicas=0')"

ns=tasks-prod limit=5
run_safe_restore CONFIRM=
verdict "restore do prod sem CONFIRM para antes de falar com o cluster" "1 0" "$([ "$rc" -ne 0 ] && echo 1 || echo 0) $(called '^kubectl')"
ns=tasks-prod limit=
run_safe_restore CONFIRM=tasks-prod
verdict "restore do prod com CONFIRM=tasks-prod restaura" "0 1" "$rc $(called 'tasks-prod exec .* pg_restore -U postgres')"
ns=

run_safe_restore STUB_LEFT=pod/tasks-api-1
verdict "pod da API que não sai: falha sem o pg_restore --clean e a API volta" "1 0 1" "$rc $(called 'pg_restore -U postgres') $(called 'scale deploy/tasks-api --replicas=2')"
verdict "pod da API que não sai: diz o motivo" 1 "$(said 'ainda tem pods')"

run_safe_restore STUB_ADMISSION='admission webhook "policy.sigstore.dev" denied the request'
verdict "pod recusado pelo cluster: falha sem parar a API" "1 0" "$rc $(called ' scale ')"
verdict "pod recusado pelo cluster: mostra o motivo" "1 1" "$(said 'A API não foi parada') $(said 'policy.sigstore.dev')"

run_safe_restore STUB_ADMISSION='pods "restore-check-x" is forbidden: exceeded quota: dev-ceiling'
verdict "cota cheia não impede o restore, porque a API libera a dela ao parar" 0 "$rc"

run_safe_restore STUB_ADMISSION='pods "restore-check-x" is forbidden: violates PodSecurity "restricted:latest"'
verdict "pod recusado pelo Pod Security: falha sem parar a API" "1 0" "$rc $(called ' scale ')"

run_safe_restore STUB_REPLICAS=0 REPLICAS=2 STUB_ADMISSION='admission webhook "policy.sigstore.dev" denied the request'
verdict "API já em zero e pod recusado: avisa e restaura" "0 1 1" "$rc $(said 'já estava em zero') $(called 'pg_restore -U postgres')"

run_safe_restore STUB_DUMP=fail
verdict "sem dump de segurança o restore falha" 1 "$rc"
verdict "sem dump de segurança o pg_restore --clean não roda" 0 "$(called 'pg_restore -U postgres')"
verdict "sem dump de segurança a API volta" 1 "$(called 'scale deploy/tasks-api --replicas=2')"
verdict "sem dump de segurança a mensagem diz como seguir" 1 "$(said 'SKIP_SAFETY_DUMP=1')"

run_safe_restore STUB_DUMP=cut
verdict "dump de segurança cortado, com o kubectl saindo com 0: o banco não é tocado e a API volta" "1 0 1" "$rc $(called 'pg_restore -U postgres') $(called 'scale deploy/tasks-api --replicas=2')"
verdict "dump de segurança cortado não fica com nome de dump" 0 "$(dumps_with '^cortado$')"
verdict "dump de segurança cortado: diz o motivo" 1 "$(said 'reler o dump inteiro')"

for source_dump in cortado sem-tabela; do
  run_safe_restore
  verdict "dump $source_dump para restaurar: falha sem parar a API" "1 0 1" "$rc $(called ' scale ') $(said 'como um dump inteiro com a tabela tasks')"
done
source_dump=

run_safe_restore STUB_DUMP=fail SKIP_SAFETY_DUMP=1
verdict "SKIP_SAFETY_DUMP=1 restaura um banco que não aceita dump" "0 1" "$rc $(called 'pg_restore -U postgres')"

run_safe_restore STUB_DUMP=fail SKIP_SAFETY_DUMP=0
verdict "SKIP_SAFETY_DUMP=0 não dispensa o dump" "1 0" "$rc $(called 'pg_restore -U postgres')"

for how in committed commits-later; do
  run_safe_restore STUB_RESTORE="$how"
  verdict "conexão perdida, $how: falha" 137 "$rc"
  verdict "conexão perdida, $how: não diz que foi desfeita" 0 "$(said 'foi desfeita')"
  verdict "conexão perdida, $how: diz que foi confirmada" 1 "$(said 'foi confirmada')"
  verdict "conexão perdida, $how: repõe as permissões antes de a API voltar" 1 "$(in_order 'pg_restore -U postgres' '^app-role' 'scale .*--replicas=2')"
done

run_safe_restore STUB_RESTORE=committed STUB_ROLE=hung APP_ROLE_LIMIT_S=1
verdict "app-role.sh travado depois da conferência: a API volta sem esperar por ele" "1 1" "$([ "$took" -lt 35 ] && echo 1 || echo 0) $(called 'scale deploy/tasks-api --replicas=2')"
verdict "app-role.sh travado depois da conferência: avisa que faltam as permissões" 1 "$(said 'a API volta sem permissões')"

run_safe_restore STUB_RESTORE=rolled-back
verdict "restore recusado pelo banco: falha" 137 "$rc"
verdict "restore recusado pelo banco: confere a sessão e depois o OID" 1 "$(in_order 'pg_restore -U postgres' 'pg_stat_activity')"
verdict "restore recusado pelo banco: diz que foi desfeita" 1 "$(said 'foi desfeita')"
verdict "restore recusado pelo banco: a API volta" 1 "$(called 'scale deploy/tasks-api --replicas=2')"

for how in hung pod-gone; do
  run_safe_restore STUB_RESTORE="$how"
  verdict "estado desconhecido, $how: falha" 137 "$rc"
  verdict "estado desconhecido, $how: não afirma nada sobre a transação" 0 "$(said 'foi (desfeita|confirmada)')"
  verdict "estado desconhecido, $how: diz que não sabe" 1 "$(said 'não foi possível saber')"
  verdict "estado desconhecido, $how: aponta o dump do estado anterior" 1 "$(tail -n 2 "$rs/out.txt" | grep -cE "estado anterior.*tasks-dev-[0-9]+-[0-9]+\.dump" || true)"
  verdict "estado desconhecido, $how: a API volta" 1 "$(called 'scale deploy/tasks-api --replicas=2')"
done

run_safe_restore STUB_RESTORE=mute
verdict "Postgres mudo: a conferência para em até 150 s" 1 "$([ $((15 * $(called '^sleep '))) -le 150 ] && echo 1 || echo 0)"
verdict "Postgres mudo: diz que não sabe e a API volta" "1 1" "$(said 'não foi possível saber') $(called 'scale deploy/tasks-api --replicas=2')"

start_oid=0
run_safe_restore STUB_RESTORE=rolled-back
start_oid=
verdict "sem a tabela tasks antes e depois: não afirma nada sobre a transação" "0 1" "$(said 'foi (desfeita|confirmada)') $(said 'não foi possível saber')"

for signal in INT:130 TERM:143 HUP:129; do
  run_safe_restore STUB_SIGNAL_AT=restore STUB_SIGNAL="${signal%:*}" STUB_RESTORE=ok
  verdict "${signal%:*} durante o pg_restore que confirma: código de saída" "${signal#*:}" "$rc"
  verdict "${signal%:*} durante o pg_restore que confirma: avisa, repõe as permissões e devolve a API" "1 1" "$(said 'foi confirmada') $(in_order 'pg_restore -U postgres' '^app-role' 'scale .*--replicas=2')"

  run_safe_restore STUB_SIGNAL_AT=check STUB_SIGNAL="${signal%:*}" STUB_RESTORE=commits-later
  verdict "${signal%:*} durante a conferência: termina a conferência e devolve a API" "1 1" "$(said 'foi confirmada') $(called 'scale deploy/tasks-api --replicas=2')"

  run_safe_restore STUB_SIGNAL_AT=app-role STUB_SIGNAL="${signal%:*}"
  verdict "${signal%:*} durante o app-role.sh: repõe as permissões antes de devolver a API" "2 1 1" "$(called '^app-role') $(said 'foi confirmada') $(called 'scale deploy/tasks-api --replicas=2')"
done

run_pitr() {
  : >"$log"
  rc=0
  env -u KEEP -u SYSID -u ALLOW_GAP "$@" PATH="$rs/bin:$work/bin:$PATH" STUB_OID="$rs/oid" bash "$rs/scripts/pitr-restore.sh" tasks-dev latest ctx >"$rs/out.txt" 2>&1 || rc=$?
}
pitr_files() { find "$rs" -maxdepth 1 -name 'pitr.dump*' | wc -l | tr -d ' '; }

echo antigo >"$rs/pitr.dump"
run_pitr DUMP="$rs/pitr.dump"
verdict "pitr-restore.sh recusa um DUMP que já existe" 1 "$rc"
verdict "pitr-restore.sh não toca no DUMP que já existe" antigo "$(cat "$rs/pitr.dump")"
verdict "pitr-restore.sh recusa antes de criar o pod" 0 "$(called '^kubectl apply ')"

rm -f "$rs/pitr.dump"
run_pitr DUMP="$rs/pitr.dump" STUB_DUMP=fail
verdict "pg_dump interrompido no pitr-restore.sh falha" 1 "$rc"
verdict "pg_dump interrompido não deixa arquivo" 0 "$(pitr_files)"

run_pitr DUMP="$rs/pitr.dump" STUB_DUMP=cut
verdict "pg_dump cortado no pitr-restore.sh falha e não deixa arquivo" "1 0" "$rc $(pitr_files)"

rm -f "$rs/pitr.dump"
run_pitr DUMP="$rs/pitr.dump"
verdict "pitr-restore.sh grava o DUMP e termina com 0" "0 novo" "$rc $(cat "$rs/pitr.dump" 2>/dev/null || true)"
verdict "pitr-restore.sh não deixa o parcial" 1 "$(pitr_files)"
allow_gap() { grep -A1 'name: ALLOW_GAP' "$rs/oid.yaml" | grep -c 'value: "1"' || true; }
verdict "pitr-restore.sh não aceita lacuna por padrão" 0 "$(allow_gap)"

run_pitr ALLOW_GAP=1 STUB_GAP="AVISO: lacuna no arquivo"
verdict "ALLOW_GAP=1 chega ao pod e o aviso aparece" "0 1 1" "$rc $(allow_gap) $(said 'AVISO: lacuna no arquivo')"

if [ "$fails" -ne 0 ]; then
  echo "$fails verificação(ões) falharam" >&2
  exit 1
fi
echo "todas as verificações passaram"
