# Runbook: backup do Postgres

Alertas do grupo `backups` em `infra/terraform/values/kube-prometheus-stack.yaml`. O CronJob `postgres-backup` roda às 21h (`America/Belem`) no `tasks-dev` e no `tasks-prod` ([ADR 0011](../adr/0011-backup-agendado-com-restore-verificado.md)). A cópia cifrada fora do notebook roda às 21h30, no host, pela tarefa agendada `homelab-offsite-backup` ([ADR 0012](../adr/0012-copia-do-backup-fora-do-cluster-com-age.md)). Troque `<NS>` pelo namespace do alerta.

## PostgresBackupJobFailed

Um job do CronJob `postgres-backup`, agendado ou criado com `--from=cronjob`, falhou nas últimas 26 h e nenhum job iniciado depois dele terminou com sucesso. O job só dá o nome final ao dump depois de restaurá-lo numa instância efêmera e conferir a contagem de linhas com o snapshot da origem; um job falho não deixa arquivo novo.

```bash
kubectl get jobs -n <NS> --context k3d-homelab -l app.kubernetes.io/name=postgres-backup
kubectl logs job/<JOB> -n <NS> --context k3d-homelab
```

| Mensagem no log | Causa | O que fazer |
| --- | --- | --- |
| `postgres não respondeu após 30 tentativas` | Postgres fora, ou a NetworkPolicy `postgres-backup` sem efeito para o pod novo | `kubectl get pod postgres-0 -n <NS>`; rodar um job manual |
| `restore com N tarefas, o snapshot do dump tem M` | O dump não reproduz a origem | Não apagar dumps antigos; abrir o dump com `pg_restore --list` e comparar |
| `password authentication failed for user "backup"` | Papel `backup` ausente ou senha trocada no Secret | `bash scripts/backup-role.sh <NS>` |

Job manual depois da correção:

```bash
kubectl create job --from=cronjob/postgres-backup backup-manual-<N> -n <NS> --context k3d-homelab
```

## PostgresBackupTooOld

O último job com sucesso tem mais de 26 h. Ou o CronJob não rodou (cluster desligado às 21h, `suspend: true`) ou os jobs estão falhando; veja o runbook acima. Com o notebook desligado no horário, o primeiro job manual resolve: o job criado com `--from=cronjob` pertence ao CronJob e atualiza o `lastSuccessfulTime` quando termina com sucesso.

## PostgresBackupNeverSucceeded

O CronJob existe há mais de 26 h e nunca teve sucesso. Num ambiente novo, o PVC `postgres-backups` fica `Pending` até o primeiro job e o papel `backup` precisa existir antes dele: rode `bash scripts/backup-role.sh <NS>` e um job manual.

## OffsiteBackupTooOld

A última rodada do `scripts/offsite-backup.sh` sem falhas tem mais de 26 h. O script só grava o horário quando copiou o state e todos os namespaces; uma rodada com `falha em <ns>` não conta. Se o notebook ficou desligado no horário de mais de uma rodada, o alerta dispara uns 10 min depois de ligar e fica até a próxima rodada sem falhas; rodar a tarefa à mão resolve. Com `OFFSITE_DIR` apontando para a pasta de destino:

```bash
MSYS_NO_PATHCONV=1 schtasks /Query /TN homelab-offsite-backup /V /FO LIST
tail -n 20 "$OFFSITE_DIR/offsite-backup.log" "$OFFSITE_DIR/task-output.log"
cat "$OFFSITE_DIR/last-success"
```

| No log | Causa | O que fazer |
| --- | --- | --- |
| Nenhuma linha desde o último sucesso | A tarefa não rodou: notebook desligado, usuário deslogado ou Docker parado às 21h30 | Rodar a tarefa à mão |
| `falha em <ns>` | PVC `postgres-backups` ausente, container do nó parado ou `kubectl` sem o contexto | `kubectl get pvc postgres-backups -n <ns> --context k3d-homelab` |
| `erro na linha N` | Falha fora da cópia dos namespaces: `age` fora do caminho em `AGE`, chave pública vazia, state ou destino sem escrita | Conferir `AGE` e `AGE_RECIPIENTS_FILE` no wrapper da tarefa |
| `cópia concluída, mas a métrica não foi gravada em <nó>` | A cópia terminou, mas o container do nó tem outro nome ou está parado; o `last-success` fica no horário antigo | `docker ps --filter name=k3d-` e `METRICS_NODE` no wrapper |

Depois da correção, rode a tarefa e confira o horário no Prometheus:

```bash
MSYS_NO_PATHCONV=1 schtasks /Run /TN homelab-offsite-backup
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'homelab_offsite_backup_last_success_timestamp_seconds'
```

## OffsiteBackupMetricAbsent

O Prometheus está há 1 h sem a série `homelab_offsite_backup_last_success_timestamp_seconds`, e sem ela o `OffsiteBackupTooOld` não dispara. Ao fim de cada rodada sem falhas, o script grava a série em `/var/lib/node-exporter/textfile/offsite_backup.prom`, dentro do container do nó `k3d-homelab-server-0`, e o node-exporter desse nó lê o diretório pelo coletor textfile. Depois de recriar o cluster, a série só volta na próxima rodada; rodar a tarefa à mão logo depois da subida evita este alerta.

```bash
MSYS_NO_PATHCONV=1 docker exec k3d-homelab-server-0 cat /var/lib/node-exporter/textfile/offsite_backup.prom
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'node_textfile_scrape_error'
kubectl get ds kube-prometheus-stack-prometheus-node-exporter -n node-exporter --context k3d-homelab -o jsonpath='{.spec.template.spec.containers[0].args}'
```

| Situação | Causa | O que fazer |
| --- | --- | --- |
| Arquivo ausente | Cluster recriado, porque o arquivo vive no container do nó, ou nenhuma rodada sem falhas desde a subida | Rodar a tarefa à mão |
| `node_textfile_scrape_error` igual a 1 na instância do `k3d-homelab-server-0` | Arquivo malformado ou sem permissão de leitura | Apagar o arquivo e rodar a tarefa |
| Arquivo presente, erro igual a 0 e nenhum `--collector.textfile.directory` nos args | O DaemonSet perdeu o flag ou o mount | `terraform -chdir=infra/terraform plan` e aplicar |
