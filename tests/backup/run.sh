#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin" "$work/scripts" "$work/infra/terraform"
cp "$repo/scripts/restore.sh" "$repo/scripts/offsite-backup.sh" "$work/scripts/"
printf '#!/usr/bin/env bash\nexit 0\n' >"$work/scripts/app-role.sh"

cat >"$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >>"$STUB_LOG"
if [ "${STUB_HANG:-}" = kubectl ]; then exec "$REAL_SLEEP" 600; fi
if [ "$(grep -c '^kubectl ' "$STUB_LOG")" -le "${STUB_API_DOWN:-0}" ]; then exit 1; fi
case "$*" in
  *"pg_restore --list"*) cat >/dev/null ;;
  *"pg_restore -U postgres"*) cat >/dev/null ;;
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
  env -u REPLICAS PATH="$work/bin:$PATH" STUB_REPLICAS="$1" "${extra[@]}" \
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
offsite_keep=$(sed -n 's/^keep="${KEEP:-\([0-9]*\)}"$/\1/p' "$repo/scripts/offsite-backup.sh")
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

run_offsite TF_STATE= KEEP=1 STUB_RECENT="$recent" STUB_RM_FAILS=20260101T000000Z.dump.age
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
run_again KEEP=1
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

if [ "$fails" -ne 0 ]; then
  echo "$fails verificação(ões) falharam" >&2
  exit 1
fi
echo "todas as verificações passaram"
