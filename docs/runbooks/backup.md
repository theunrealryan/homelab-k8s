# Runbook: backup do Postgres

Alertas do grupo `backups` em `infra/terraform/values/kube-prometheus-stack.yaml`. O CronJob `postgres-backup` roda às 21h (`America/Belem`) no `tasks-dev` e no `tasks-prod` ([ADR 0011](../adr/0011-backup-agendado-com-restore-verificado.md)). Troque `<NS>` pelo namespace do alerta.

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
