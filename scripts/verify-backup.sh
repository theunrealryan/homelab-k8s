#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: verify-backup.sh <namespace> <arquivo.dump> [contexto]}"
file="${2:?uso: verify-backup.sh <namespace> <arquivo.dump> [contexto]}"
ctx="${3:-k3d-homelab}"
key="${AGE_IDENTITY_FILE-}"
if [ -n "${AGE_IDENTITY_FILE+x}" ] && [ -z "$key" ]; then
  echo "FALHOU em $ns: AGE_IDENTITY_FILE está vazia; aponte para a chave privada" >&2
  exit 1
fi
if [ -n "$key" ]; then copies="${OFFSITE_DIR:?defina OFFSITE_DIR com a pasta das cópias cifradas}/$ns"; fi

work=$(mktemp -d)
proven=""
finish() {
  rm -rf "$work"
  if [ -n "$key" ] && [ -z "$proven" ]; then rm -f "$file"; fi
}
trap finish EXIT
fail() { echo "FALHOU em $ns: $*" >&2; exit 1; }
in_postgres() { kubectl exec -i -n "$ns" postgres-0 -c postgres --context "$ctx" -- "$@"; }

if [ -n "$key" ]; then
  rm -f "$file"
  copy=$(find "$copies" -maxdepth 1 -type f -name 'tasks-*.dump.age' | sort | tail -n 1) || fail "não consegui listar $copies"
  [ -n "$copy" ] || fail "nenhuma cópia em $copies"
  "${AGE:-age}" -d -i "$key" -o "$file" "$copy" || fail "o age não decifrou $copy"
  echo "decifrado: $copy"
fi
[ -s "$file" ] || fail "$file não existe ou está vazio"

in_postgres pg_restore --data-only -f - <"$file" >"$work/dump.sql" || fail "o pg_restore não leu $file"
in_postgres pg_dump -U postgres -d tasks --data-only </dev/null >"$work/banco.sql" || fail "o pg_dump não leu o banco"
for side in dump banco; do
  grep -q '^COPY public.tasks ' "$work/$side.sql" || fail "a tabela tasks não está no lado: $side"
  grep -vE '^(--|$|\\(un)?restrict )' "$work/$side.sql" | LC_ALL=C sort >"$work/$side.txt"
done
diff "$work/dump.txt" "$work/banco.txt" || fail "o dump (<) e o banco (>) têm dados diferentes"

count=$(sed -n '/^COPY public.tasks /,/^\\\.$/p' "$work/dump.sql" | wc -l)
proven=1
echo "ok $ns: $((count - 2)) tarefas, com as sequências e as migrations, iguais no dump e no banco"
