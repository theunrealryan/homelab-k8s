#!/usr/bin/env bash
set -euo pipefail

image="${1:?uso: verify.sh <imagem do Postgres>}"
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
export PG_CONTAINER="verify-backup-$$"
trap 'docker rm -f "$PG_CONTAINER" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin" "$work/off/tasks-prod"
cat >"$work/bin/kubectl" <<'EOS'
#!/usr/bin/env bash
if [ -n "${STUB_API_DOWN:-}" ]; then
  echo "The connection to the server 127.0.0.1:6550 was refused" >&2
  exit 1
fi
flags=()
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
  if [ "$1" = -i ]; then flags=(-i); fi
  shift
done
shift
if [ -n "${STUB_CUT:-}" ] && [ "$1" = pg_dump ]; then
  docker exec "$PG_CONTAINER" "$@" | head -c "$STUB_CUT"
  exit 0
fi
exec docker exec "${flags[@]}" "$PG_CONTAINER" "$@"
EOS
cat >"$work/bin/age" <<'EOS'
#!/usr/bin/env bash
if [ "$#" -ne 6 ]; then
  echo "age: esperava ler a cópia da entrada padrão" >&2
  exit 1
fi
if [ "$(head -n 1 "$6")" != "$(cat "$3")" ]; then
  echo "age: error: no identity matched any of the recipients" >&2
  exit 1
fi
tail -n +2 "$6" >"$5"
EOS
chmod +x "$work/bin/"*
echo chave-certa >"$work/key"
echo outra-chave >"$work/wrong-key"

docker run -d --name "$PG_CONTAINER" -e POSTGRES_PASSWORD=ci "$image" >/dev/null
timeout 60 bash -c 'until docker exec "$PG_CONTAINER" pg_isready -q -h 127.0.0.1 -U postgres; do sleep 1; done'
sql() { docker exec -i "$PG_CONTAINER" psql -X -q -U postgres -d tasks -v ON_ERROR_STOP=1 -tA; }
docker exec "$PG_CONTAINER" createdb -U postgres tasks
cat "$repo"/app/tasks_api/migrations/*.sql | sql
echo "create table schema_migrations (version integer primary key, name text not null); insert into schema_migrations values (1, 'um')" | sql

save_copy() {
  { cat "$work/key"; docker exec "$PG_CONTAINER" pg_dump -U postgres -d tasks -Fc; } >"$work/off/tasks-prod/tasks-20260101T000000Z.dump.age"
}

verdict() {
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: esperado $2, obtido $3"; fails=$((fails + 1)); fi
}

verify() {
  rc=0
  env -u AGE_IDENTITY_FILE PATH="$work/bin:$PATH" OFFSITE_DIR="$work/off" "$@" \
    bash "$repo/scripts/verify-backup.sh" tasks-prod "$work/prod.dump" ctx >"$work/out.txt" 2>&1 </dev/null || rc=$?
}

accepts() {
  local label=$1 count=$2
  shift 2
  verify "$@"
  verdict "$label: aceita" 0 "$rc"
  verdict "$label: mostra a contagem" 1 "$(grep -c "^ok tasks-prod: $count tarefas" "$work/out.txt" || true)"
}

refuses() {
  local label=$1
  shift
  verify "$@"
  verdict "$label: recusa" 1 "$rc"
  verdict "$label: não diz ok" 0 "$(grep -cE '^ok | ok$' "$work/out.txt" || true)"
}

dump_left() { if [ -e "$work/prod.dump" ]; then echo 1; else echo 0; fi; }

for rows in 0 3; do
  if [ "$rows" -gt 0 ]; then
    echo "insert into tasks (title) select 'ação \"' || g || '\" \\ fim' from generate_series(1, $rows) g" | sql
  fi
  save_copy
  accepts "$rows tarefas, cópia boa" "$rows" AGE_IDENTITY_FILE="$work/key"
  accepts "$rows tarefas, dump já decifrado" "$rows"

  refuses "$rows tarefas, chave errada com o dump de antes no lugar" AGE_IDENTITY_FILE="$work/wrong-key"
  verdict "$rows tarefas, chave errada: o dump de antes não fica" 0 "$(dump_left)"
  refuses "$rows tarefas, sem dump"
  verify AGE_IDENTITY_FILE="$work/key"
  refuses "$rows tarefas, variável da chave vazia com o dump de antes no lugar" AGE_IDENTITY_FILE=
  refuses "$rows tarefas, API do cluster fora" AGE_IDENTITY_FILE="$work/key" STUB_API_DOWN=1
  verdict "$rows tarefas, API fora: o dump sem prova não fica" 0 "$(dump_left)"

  cp "$work/off/tasks-prod/tasks-20260101T000000Z.dump.age" "$work/good.age"
  { cat "$work/key"; echo lixo; } >"$work/off/tasks-prod/tasks-20260101T000000Z.dump.age"
  refuses "$rows tarefas, dump corrompido" AGE_IDENTITY_FILE="$work/key"
  head -c 1500 "$work/good.age" >"$work/off/tasks-prod/tasks-20260101T000000Z.dump.age"
  refuses "$rows tarefas, dump cortado" AGE_IDENTITY_FILE="$work/key"
  cat "$work/key" >"$work/off/tasks-prod/tasks-20260101T000000Z.dump.age"
  refuses "$rows tarefas, dump vazio" AGE_IDENTITY_FILE="$work/key"
  rm "$work/off/tasks-prod/tasks-20260101T000000Z.dump.age"
  refuses "$rows tarefas, pasta sem cópia" AGE_IDENTITY_FILE="$work/key"
  refuses "$rows tarefas, pasta de cópias inexistente" AGE_IDENTITY_FILE="$work/key" OFFSITE_DIR="$work/nada"
done

backup() {
  rc=0
  env PATH="$work/bin:$PATH" BACKUP_DIR="$work/dumps" "$@" bash "$repo/scripts/backup.sh" tasks-prod ctx >"$work/out.txt" 2>&1 || rc=$?
}
dumps() { find "$work/dumps" -type f | wc -l | tr -d ' '; }
size=$(docker exec "$PG_CONTAINER" pg_dump -U postgres -d tasks -Fc | wc -c)
for cut in 0 1500 $((size / 2)) $((size - 1)); do
  backup STUB_CUT="$cut"
  verdict "backup.sh recusa e não guarda um dump cortado em $cut de $size bytes" "1 0" "$rc $(dumps)"
done
backup
verdict "backup.sh guarda o dump inteiro" "0 1" "$rc $(dumps)"

save_copy
echo "update tasks set done = true where id = 2" | sql
refuses "linha mudada depois da cópia" AGE_IDENTITY_FILE="$work/key"
save_copy
echo "select nextval('tasks_id_seq')" | sql >/dev/null
refuses "só a sequência andou depois da cópia" AGE_IDENTITY_FILE="$work/key"
save_copy
echo "insert into schema_migrations values (2, 'dois')" | sql
refuses "migration aplicada depois da cópia" AGE_IDENTITY_FILE="$work/key"
save_copy
accepts "cópia nova" 3 AGE_IDENTITY_FILE="$work/key"
echo "drop table tasks" | sql
save_copy
refuses "dump e banco sem a tabela tasks" AGE_IDENTITY_FILE="$work/key"

if [ "$fails" -ne 0 ]; then
  echo "$fails verificação(ões) falharam" >&2
  exit 1
fi
echo "todas as verificações passaram"
