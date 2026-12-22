# Runbook: backup do Postgres

Alertas do grupo `backups` em `infra/terraform/values/kube-prometheus-stack.yaml`. O CronJob `postgres-backup` roda às 21h (`America/Belem`) no `tasks-dev` e no `tasks-prod` ([ADR 0011](../adr/0011-backup-agendado-com-restore-verificado.md)). A cópia cifrada fora do notebook roda às 21h30, no host, pela tarefa agendada `homelab-offsite-backup` ([ADR 0012](../adr/0012-copia-do-backup-fora-do-cluster-com-age.md)). Troque `<NS>` pelo namespace do alerta. Os alertas deste runbook chegam ao receiver `sink`, que grava cada um como uma linha JSON no próprio log ([Roteamento de alertas](../observabilidade.md#roteamento-de-alertas)):

```bash
kubectl logs deploy/alert-sink -n monitoring --context k3d-homelab --tail=20
```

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

O último job com sucesso tem mais de 26 h. Ou o CronJob não rodou (cluster desligado às 21h, `suspend: true`) ou os jobs estão falhando; veja o runbook acima. Com o notebook desligado no horário, o primeiro job manual resolve: o job criado com `--from=cronjob` pertence ao CronJob e atualiza o `lastSuccessfulTime` quando termina com sucesso. O CronJob mostra se está suspenso, quando rodou por último e quando teve sucesso:

```bash
kubectl get cronjob postgres-backup -n <NS> --context k3d-homelab \
  -o jsonpath='{.spec.suspend} {.status.lastScheduleTime} {.status.lastSuccessfulTime}{"\n"}'
```

## PostgresBackupNeverSucceeded

O CronJob existe há mais de 26 h e nunca teve sucesso. Num ambiente novo, o PVC `postgres-backups` fica `Pending` até o primeiro job e o papel `backup` precisa existir antes dele: rode `bash scripts/backup-role.sh <NS>` e um job manual.

## OffsiteBackupTooOld

O dump mais novo de `source_namespace` na pasta de destino tem mais de 26 h. Ao fim de cada rodada sem falhas, o `scripts/offsite-backup.sh` grava, por namespace, o horário do dump mais novo que está no destino, lido do nome do arquivo. Com o CronJob às 21h e a tarefa às 21h30, o normal fica abaixo de 24 h 30 min. O alerta vem de uma de duas causas: a tarefa não terminou uma rodada sem falhas, ou terminou sem um dump novo no PVC para copiar. Se o notebook ficou desligado no horário de mais de uma rodada, o alerta dispara uns 10 min depois de ligar e fica até a próxima rodada sem falhas; rodar a tarefa à mão resolve. Com `OFFSITE_DIR` apontando para a pasta de destino:

```bash
MSYS_NO_PATHCONV=1 schtasks /Query /TN homelab-offsite-backup /V /FO LIST
tail -n 20 "$OFFSITE_DIR/offsite-backup.log" "$OFFSITE_DIR/task-output.log"
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'time() - homelab_offsite_backup_last_success_timestamp_seconds'
```

| No log | Causa | O que fazer |
| --- | --- | --- |
| Nenhuma linha desde o último sucesso, com resultado 0 ou sem execução no `schtasks /Query` | A tarefa não rodou: notebook desligado, usuário deslogado ou Docker parado às 21h30; notebook na bateria às 21h30 (`DisallowStartIfOnBatteries`) ou passando para a bateria durante a execução (`StopIfGoingOnBatteries`); rodada perdida que a tarefa não recupera (`StartWhenAvailable` desligado). Para conferir as três opções: `powershell.exe -NoProfile -Command "Get-ScheduledTask -TaskName homelab-offsite-backup \| Select-Object -ExpandProperty Settings"` | Rodar a tarefa à mão |
| Nenhuma linha em nenhum dos dois logs e resultado diferente de 0 no `schtasks /Query` | A pasta de destino sumiu (OneDrive desvinculado ou movido), e o wrapper não consegue abrir o `task-output.log` | Conferir a pasta; o script rodado à mão mostra `OFFSITE_DIR não existe` |
| Rodadas recentes com `failed=0` e nenhuma linha `<ns>/tasks-...dump.age` copiada | A tarefa roda, mas o PVC do namespace não tem dump novo. O `PostgresBackupTooOld` do mesmo namespace também dispara, a não ser que um backup manual tenha rodado depois da tarefa | Seguir o [PostgresBackupTooOld](#postgresbackuptooold); com o dump novo no PVC, rodar a tarefa à mão |
| `falha em <ns>` | PVC `postgres-backups` ausente, container do nó parado ou `kubectl` sem o contexto | `kubectl get pvc postgres-backups -n <ns> --context k3d-homelab` |
| `state do Terraform ausente ou vazio: <caminho>` | O arquivo `infra/terraform/terraform.tfstate` (ou o de `TF_STATE`) não existe ou está vazio; o script não grava `last-success` nem a métrica | Restaurar o state, ou apontar `TF_STATE` no wrapper para ele; com `TF_STATE=` vazio a cópia do state fica desligada |
| `falha no state do Terraform` | A cifra ou a escrita do state no destino falhou | Conferir `AGE` e `AGE_RECIPIENTS_FILE` no wrapper e o espaço livre no destino |
| `erro na linha N` | Falha fora da cópia: `age` fora do caminho em `AGE` ou chave pública vazia | Conferir `AGE` e `AGE_RECIPIENTS_FILE` no wrapper da tarefa |
| `cópia concluída, mas a métrica não foi gravada em <nó>` | A cópia terminou, mas o container do nó tem outro nome ou está parado; o `last-success` fica no horário antigo | `docker ps --filter name=k3d-` e `METRICS_NODE` no wrapper |

Depois da correção, rode a tarefa e confira a idade dos dumps no Prometheus:

```bash
MSYS_NO_PATHCONV=1 schtasks /Run /TN homelab-offsite-backup
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'time() - homelab_offsite_backup_newest_dump_timestamp_seconds'
```

## OffsiteBackupMetricAbsent

O Prometheus está há 1 h sem a série `homelab_offsite_backup_newest_dump_timestamp_seconds`, e sem ela o `OffsiteBackupTooOld` não dispara. Ao fim de cada rodada sem falhas, o script grava a série em `/var/lib/node-exporter/textfile/offsite_backup.prom`, dentro do container do nó `k3d-homelab-server-0`, e o node-exporter desse nó lê o diretório pelo coletor textfile. Depois de recriar o cluster, a série só volta na próxima rodada; rodar a tarefa à mão logo depois da subida evita este alerta.

```bash
MSYS_NO_PATHCONV=1 docker exec k3d-homelab-server-0 cat /var/lib/node-exporter/textfile/offsite_backup.prom
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'node_textfile_scrape_error * on (instance) group_left (nodename) node_uname_info'
kubectl get ds kube-prometheus-stack-prometheus-node-exporter -n node-exporter --context k3d-homelab -o jsonpath='{.spec.template.spec.containers[0].args}'
```

| Situação | Causa | O que fazer |
| --- | --- | --- |
| Arquivo ausente | Cluster recriado, porque o arquivo vive no container do nó, ou nenhuma rodada sem falhas desde a subida | Rodar a tarefa à mão |
| `node_textfile_scrape_error` igual a 1 na linha com `nodename="k3d-homelab-server-0"` | Arquivo malformado ou sem permissão de leitura | Apagar o arquivo e rodar a tarefa |
| Arquivo presente, erro igual a 0 e nenhum `--collector.textfile.directory` nos args | O DaemonSet perdeu o flag ou o mount | `terraform -chdir=infra/terraform plan` e aplicar |

## PVC do prod apagado

Os PVs do `data-postgres-0` e do `postgres-backups` do `tasks-prod` têm `reclaimPolicy: Retain` ([ADR 0011](../adr/0011-backup-agendado-com-restore-verificado.md)). Se alguém apaga o PVC, o PV fica `Released` com os dados no nó, e só aceita um PVC novo depois que o `spec.claimRef` é limpo. Para o `data-postgres-0`, o StatefulSet cria um PVC vazio com esse nome assim que o pod volta, então a primeira ação é pará-lo e listar o que existe:

```bash
kubectl scale statefulset postgres -n tasks-prod --replicas=0 --context k3d-homelab
kubectl get pvc -n tasks-prod --context k3d-homelab
kubectl get pv --context k3d-homelab -o custom-columns=PV:.metadata.name,FASE:.status.phase,PVC:.spec.claimRef.name,TAMANHO:.spec.capacity.storage,CLASSE:.spec.storageClassName
```

Se o `kubectl get pvc` já mostra um PVC novo e vazio com o mesmo nome (o StatefulSet ou um sync manual do Argo CD o recriam), apague-o: ele aponta para outro PV ou para nenhum. Escolha o PV `Released` que era do PVC apagado, limpe o `claimRef` e crie o PVC apontando para ele, com o nome, o tamanho e a classe que a última consulta mostra:

```bash
kubectl patch pv <PV> --context k3d-homelab --type json -p '[{"op":"remove","path":"/spec/claimRef"}]'
kubectl apply -n tasks-prod --context k3d-homelab -f - <<'YAML'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: <PVC>
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: <CLASSE>
  volumeName: <PV>
  resources:
    requests:
      storage: <TAMANHO>
YAML
kubectl wait --for=jsonpath='{.status.phase}'=Bound pv/<PV> --timeout=60s --context k3d-homelab
```

O PV volta a `Bound`. Para o `postgres-backups`, o PVC acima basta. Para o `data-postgres-0`, volte o StatefulSet a uma réplica e confira:

```bash
kubectl scale statefulset postgres -n tasks-prod --replicas=1 --context k3d-homelab
kubectl rollout status statefulset/postgres -n tasks-prod --context k3d-homelab
bash scripts/prod-preflight.sh <REVISÃO> k3d-homelab data-postgres-0,postgres-backups
```
