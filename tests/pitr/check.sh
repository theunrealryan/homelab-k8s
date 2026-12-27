#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: check.sh <namespace> [contexto]}"
ctx="${2:-k3d-homelab}"
root=$(cd "$(dirname "$0")/../.." && pwd)

q() {
  kubectl exec -n "$ns" postgres-0 -c postgres --context "$ctx" -- psql -U postgres -d tasks -XAtq -c "$1"
}

case "$(kubectl get statefulset postgres -n "$ns" --context "$ctx" -o jsonpath='{.spec.template.spec.containers[*].name}')" in
  *wal-archiver*) ;;
  *) echo "o StatefulSet postgres de $ns não tem o contêiner wal-archiver" >&2; exit 1 ;;
esac

bash "$root/tests/pitr/quota.sh" "$ns" "$ctx"

sysid=$(q "select system_identifier from pg_control_system()")
tries=0
until [ "$(kubectl exec -n "$ns" postgres-0 -c wal-archiver --context "$ctx" -- sh -c "ls /wal-archive/$sysid/base | grep -c '^2'" 2>/dev/null || true)" -ge 1 ]; do
  tries=$((tries + 1))
  if [ "$tries" -ge 90 ]; then
    echo "nenhuma base verificada em /wal-archive/$sysid/base após 180 s" >&2
    exit 1
  fi
  sleep 2
done
echo "base verificada em /wal-archive/$sysid/base"
sleep 3

failed_before=$(q "select failed_count from pg_stat_archiver")
archived() {
  q "select last_archived_wal >= '$1' from pg_stat_archiver"
}

count0=$(q "select count(*) from tasks")
q "insert into tasks (title) select 'pitr ' || g from generate_series(1, 5) g"
count1=$(q "select count(*) from tasks")
IFS='|' read -r t1 seg1 < <(q "select now(), pg_walfile_name(pg_current_wal_insert_lsn())")
echo "tarefas antes: $count0; depois de criar 5: $count1; instante do banco: $t1"

tries=0
until [ "$(archived "$seg1")" = t ]; do
  tries=$((tries + 1))
  if [ "$tries" -ge 150 ]; then
    echo "o segmento $seg1 não foi arquivado em 150 s sem forçar a troca" >&2
    exit 1
  fi
  sleep 1
done
rpo=$(q "select round(extract(epoch from last_archived_time - '$t1'::timestamptz)::numeric, 1) from pg_stat_archiver")
echo "RPO medido: ${rpo} s entre o commit e o arquivamento do segmento, sem forçar a troca (archive_timeout=$(q 'show archive_timeout'))"

q "delete from tasks where title like 'pitr %'"
count2=$(q "select count(*) from tasks")
t2=$(q "select now()")
echo "tarefas depois do DELETE: $count2; instante do banco: $t2"

q "select pg_current_xact_id()" >/dev/null
seg2=$(q "select pg_walfile_name(pg_current_wal_insert_lsn())")
q "select pg_switch_wal()" >/dev/null
tries=0
until [ "$(archived "$seg2")" = t ]; do
  tries=$((tries + 1))
  if [ "$tries" -ge 60 ]; then
    echo "o segmento $seg2 não foi arquivado em 60 s depois do pg_switch_wal" >&2
    exit 1
  fi
  sleep 1
done

at_t1=$(CLOCK_MARGIN_S=2 bash "$root/scripts/pitr-restore.sh" "$ns" "$t1" "$ctx")
at_t2=$(CLOCK_MARGIN_S=2 bash "$root/scripts/pitr-restore.sh" "$ns" "$t2" "$ctx")
failed_after=$(q "select failed_count from pg_stat_archiver")
echo "tarefas no instante antes do DELETE: $at_t1 (esperado $count1); depois do DELETE: $at_t2 (esperado $count2)"
echo "falhas do archive_command: $failed_before antes, $failed_after depois"

[ "$at_t1" = "$count1" ] || { echo "recuperação até antes do DELETE devolveu $at_t1, esperado $count1" >&2; exit 1; }
[ "$at_t2" = "$count2" ] || { echo "recuperação até depois do DELETE devolveu $at_t2, esperado $count2" >&2; exit 1; }
[ "$count2" = "$count0" ] || { echo "o DELETE não devolveu a tabela a $count0 tarefas" >&2; exit 1; }
[ "$failed_after" = "$failed_before" ] || { echo "o archive_command falhou durante o teste" >&2; exit 1; }
if [ -n "${OLD_COUNT:-}" ]; then
  start=$(date +%s)
  old=$(kubectl exec -n "$ns" postgres-0 -c wal-archiver --context "$ctx" -- sh -c 'ls /wal-archive' | grep -v -x -e "$sysid" -e 'lost+found' | head -n 1 || true)
  [ -n "$old" ] || { echo "o arquivo não tem o identificador do banco anterior ao volume novo" >&2; exit 1; }
  at_old=$(SYSID="$old" bash "$root/scripts/pitr-restore.sh" "$ns" latest "$ctx")
  wrong=$(SYSID=1 bash "$root/scripts/pitr-restore.sh" "$ns" latest "$ctx" 2>&1 || true)
  echo "tarefas recuperadas do arquivo do volume perdido ($old): $at_old (esperado $OLD_COUNT) em $(($(date +%s) - start)) s"
  [ "$at_old" = "$OLD_COUNT" ] || { echo "o arquivo do volume perdido devolveu $at_old, esperado $OLD_COUNT" >&2; exit 1; }
  grep -q -F "$old" <<<"$wrong" || { echo "SYSID errado não listou os identificadores do arquivo" >&2; exit 1; }
fi
echo "PITR ok"
