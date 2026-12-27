# Runbook: backup do Postgres

Alertas do grupo `backups` em `infra/terraform/values/kube-prometheus-stack.yaml`. O CronJob `postgres-backup` roda às 21h (`America/Belem`) no `tasks-dev` e no `tasks-prod` ([ADR 0011](../adr/0011-backup-agendado-com-restore-verificado.md)). A cópia cifrada fora do notebook roda às 21h30, no host, pela tarefa agendada `homelab-offsite-backup` ([ADR 0012](../adr/0012-copia-do-backup-fora-do-cluster-com-age.md)). Troque `<NS>` pelo namespace do alerta. Os alertas deste runbook chegam ao receiver `sink`, que grava cada um como uma linha JSON no próprio log, com o link da seção certa em `runbook_url` ([Roteamento de alertas](../observabilidade.md#roteamento-de-alertas)):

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
| `postgres não respondeu em 600 s` | Postgres fora, ou a NetworkPolicy `postgres-backup` sem efeito para o pod novo | `kubectl get pod postgres-0 -n <NS> --context k3d-homelab`; rodar um job manual |
| `restore com N tarefas, o snapshot do dump tem M` | O dump não reproduz a origem | Não apagar dumps antigos; abrir o dump com `pg_restore --list` e comparar |
| `password authentication failed for user "backup"` | Papel `backup` ausente ou senha trocada no Secret | `bash scripts/backup-role.sh <NS>` |

Job manual depois da correção:

```bash
kubectl create job --from=cronjob/postgres-backup backup-manual-<N> -n <NS> --context k3d-homelab
```

## PostgresBackupTooOld

O último job com sucesso tem mais de 26 h. Ou o CronJob não criou a rodada (cluster desligado, `suspend: true`, criação negada) ou os jobs estão falhando; veja o runbook acima. Se o notebook estava desligado às 21h, a rodada perdida roda sozinha quando o cluster volta, até as 20h do dia seguinte. No `tasks-prod`, criar o job também passa pelo policy-controller: com o webhook fora do ar a criação é negada, o CronJob registra o evento `FailedCreate` e tenta de novo sozinho. Fora desses casos, um job manual resolve: o job criado com `--from=cronjob` pertence ao CronJob e atualiza o `lastSuccessfulTime` quando termina com sucesso. Os comandos mostram se o CronJob está suspenso, quando rodou por último, quando teve sucesso e os eventos dele:

```bash
kubectl get cronjob postgres-backup -n <NS> --context k3d-homelab \
  -o jsonpath='{.spec.suspend} {.status.lastScheduleTime} {.status.lastSuccessfulTime}{"\n"}'
kubectl get events -n <NS> --context k3d-homelab --field-selector involvedObject.name=postgres-backup
```

## PostgresBackupNeverSucceeded

O CronJob existe há mais de 26 h e nunca teve sucesso. Num ambiente novo, o PVC `postgres-backups` fica `Pending` até o primeiro job e o papel `backup` precisa existir antes dele: rode `bash scripts/backup-role.sh <NS>` e um job manual.

## OffsiteBackupTooOld

O dump mais novo de `source_namespace` na pasta de destino tem mais de 26 h. Ao fim de cada rodada sem falhas, o `scripts/offsite-backup.sh` grava, por namespace, o horário do dump mais novo que está no destino, lido do nome do arquivo, sem contar os de 0 byte. Com o CronJob às 21h e a tarefa às 21h30, o normal fica abaixo de 24 h 30 min. O alerta vem de uma de duas causas: a tarefa não terminou uma rodada sem falhas, ou terminou sem um dump novo no PVC para copiar. Se o notebook ficou desligado no horário de uma rodada, o alerta dispara uns 10 min depois de ligar no dia seguinte e fica até a próxima rodada sem falhas, mesmo com o dump recuperado no PVC. Rodar a tarefa à mão depois que o job recuperado terminar resolve. A pasta de destino é a do `OFFSITE_DIR` da tarefa:

```bash
OFFSITE_DIR=~/OneDrive/homelab-backups
MSYS_NO_PATHCONV=1 schtasks /Query /TN homelab-offsite-backup /V /FO LIST
tail -n 20 "$OFFSITE_DIR/offsite-backup.log" "$OFFSITE_DIR/task-output.log"
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'time() - homelab_offsite_backup_last_success_timestamp_seconds'
```

| No log | Causa | O que fazer |
| --- | --- | --- |
| Nenhuma linha desde o último sucesso, com resultado 0 ou sem execução no `schtasks /Query` | A tarefa não rodou: notebook desligado, usuário deslogado ou Docker parado às 21h30; notebook na bateria às 21h30 (`DisallowStartIfOnBatteries`) ou passando para a bateria durante a execução (`StopIfGoingOnBatteries`); rodada perdida que a tarefa não recupera (`StartWhenAvailable` desligado). Para conferir as três opções: `powershell.exe -NoProfile -Command "Get-ScheduledTask -TaskName homelab-offsite-backup \| Select-Object -ExpandProperty Settings"` | Rodar a tarefa à mão |
| Nenhuma linha em nenhum dos dois logs e resultado diferente de 0 no `schtasks /Query` | A pasta de destino sumiu (OneDrive desvinculado ou movido), e o wrapper não consegue abrir o `task-output.log` | Conferir a pasta; o script rodado à mão mostra `OFFSITE_DIR não existe` |
| Rodadas recentes com `failed=0` e nenhuma linha `<ns>/tasks-...dump.age` copiada | A tarefa roda, mas o PVC do namespace não tem dump novo. O `PostgresBackupTooOld` do mesmo namespace também dispara, a não ser que um backup manual tenha rodado depois da tarefa | Seguir o [PostgresBackupTooOld](#postgresbackuptooold); com o dump novo no PVC, rodar a tarefa à mão |
| `esperando o dump do dia em <ns>` sem uma linha `copied=` depois, ou `sem o dump do dia em <ns>` | O cluster ainda não subiu ou o CronJob não rodou desde as últimas 21h. O que já existia foi copiado antes da espera, que dura até 60 min | `kubectl get nodes --context k3d-homelab`; com o cluster de pé, seguir o [PostgresBackupTooOld](#postgresbackuptooold) |
| `falha ao copiar <ns>/<dump>` | O dump está vazio ou a cifra dele falhou; os outros foram copiados. A rodada segue terminando com código 1 enquanto o arquivo estiver no PVC. Se todos os dumps novos e o state falham, o `age` está fora do caminho em `AGE` | Conferir o tamanho do dump no nó e apagar só ele se estiver vazio; se todos falham, conferir `AGE` no wrapper |
| `falha em <ns>` | PVC `postgres-backups` ausente, container do nó parado, `kubectl` sem o contexto ou `<ns>/recipient.sha256` que não abre no destino | `kubectl get pvc postgres-backups -n <ns> --context k3d-homelab`; conferir se o OneDrive está rodando |
| `a chave age mudou: cifrando de novo em <pasta>` | A chave pública em `AGE_RECIPIENTS_FILE` não é a da última rodada. Se a linha se repete toda noite, algum arquivo está falhando e a troca não termina | Se a troca não foi intencional, voltar a chave pública anterior e rodar a tarefa; se foi, corrigir a falha que aparece junto |
| `<pasta>: N cópia(s) da chave antiga guardada(s) como *.age.chave-<impressão>` | A troca da chave guardou a versão anterior de cada cópia que cifrou de novo | Abrir uma cópia com a chave privada nova; só depois apagar os arquivos com esse sufixo. Se a troca foi engano, voltar a chave pública anterior e usar os arquivos com o sufixo |
| `<pasta>: N cópia(s) fora da origem só abrem com a chave antiga` | A chave foi trocada e esses arquivos não existem mais na origem para cifrar de novo; a troca não os apaga | Guardar a chave privada antiga até a retenção removê-los |
| `sem impressão da chave em <pasta>` | Primeira rodada na pasta, ou o `recipient.sha256` foi apagado. As cópias existentes contam como da chave atual | Nada, se a chave nunca foi trocada; se foi, [forçar a cifra](../backup-dr.md#cópia-fora-do-cluster) |
| `state do Terraform ausente ou vazio: <caminho>` | O arquivo `infra/terraform/terraform.tfstate` (ou o de `TF_STATE`) não existe ou está vazio; o script não grava `last-success` nem a métrica | Restaurar o state, ou apontar `TF_STATE` no wrapper para ele; com `TF_STATE=` vazio a cópia do state fica desligada |
| `falha no state do Terraform` | A cifra ou a escrita do state no destino falhou, ou `terraform/recipient.sha256` não abre | Conferir `AGE` e `AGE_RECIPIENTS_FILE` no wrapper e o espaço livre no destino |
| `erro na linha N` | Falha fora da cópia. Na linha do `test -s "$recipients"`, o arquivo da chave pública não existe ou está vazio | Conferir `AGE_RECIPIENTS_FILE` no wrapper da tarefa; em outra linha, ver o comando dela em `scripts/offsite-backup.sh` |
| `cópia concluída, mas a métrica não foi gravada em <nó>` | A cópia terminou, mas o container do nó tem outro nome ou está parado; o `last-success` fica no horário antigo | `docker ps --filter name=k3d-` e `METRICS_NODE` no wrapper |

Depois da correção, rode a tarefa e confira a idade dos dumps no Prometheus:

```bash
MSYS_NO_PATHCONV=1 schtasks /Run /TN homelab-offsite-backup
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'time() - homelab_offsite_backup_newest_dump_timestamp_seconds'
```

## OffsiteBackupMetricAbsent

O Prometheus está há 1 h sem a série `homelab_offsite_backup_newest_dump_timestamp_seconds` do namespace em `source_namespace`, e sem ela o `OffsiteBackupTooOld` não dispara para ele. O alerta sai uma vez para cada namespace, `tasks-dev` e `tasks-prod`. Ao fim de cada rodada sem falhas, o script grava a série em `/var/lib/node-exporter/textfile/offsite_backup.prom`, dentro do container do nó `k3d-homelab-server-0`, e o node-exporter desse nó lê o diretório pelo coletor textfile. Depois de recriar o cluster, a série só volta na próxima rodada; rodar a tarefa à mão logo depois da subida evita este alerta.

```bash
MSYS_NO_PATHCONV=1 docker exec k3d-homelab-server-0 cat /var/lib/node-exporter/textfile/offsite_backup.prom
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'node_textfile_scrape_error * on (instance) group_left (nodename) node_uname_info'
kubectl get ds kube-prometheus-stack-prometheus-node-exporter -n node-exporter --context k3d-homelab -o jsonpath='{.spec.template.spec.containers[0].args}'
```

| Situação | Causa | O que fazer |
| --- | --- | --- |
| Arquivo presente, sem a linha do namespace do alerta | A última rodada foi parcial, como `offsite-backup.sh tasks-dev`: cada rodada regrava o arquivo só com os namespaces que recebeu | Rodar a tarefa à mão, que copia os dois |
| Arquivo ausente | Cluster recriado, porque o arquivo vive no container do nó, ou nenhuma rodada sem falhas desde a subida | Rodar a tarefa à mão |
| `node_textfile_scrape_error` igual a 1 na linha com `nodename="k3d-homelab-server-0"` | Arquivo malformado ou sem permissão de leitura | Apagar o arquivo e rodar a tarefa |
| Arquivo presente, erro igual a 0 e nenhum `--collector.textfile.directory` nos args | O DaemonSet perdeu o flag ou o mount | `terraform -chdir=infra/terraform plan` e aplicar |

## PVC do prod apagado

Os PVs do `data-postgres-0` e do `postgres-backups` do `tasks-prod` têm `reclaimPolicy: Retain` ([ADR 0011](../adr/0011-backup-agendado-com-restore-verificado.md)). Se alguém apaga o PVC, o PV fica `Released` com os dados no nó, e só aceita um PVC novo depois que o `spec.claimRef` é limpo. Para o `data-postgres-0`, o StatefulSet cria um PVC vazio com esse nome assim que o pod volta, então a primeira ação é pará-lo e listar o que existe:

```bash
kubectl scale statefulset postgres -n tasks-prod --replicas=0 --context k3d-homelab
kubectl get pvc -n tasks-prod --context k3d-homelab
kubectl get pv --context k3d-homelab -o custom-columns=PV:.metadata.name,FASE:.status.phase,NAMESPACE:.spec.claimRef.namespace,PVC:.spec.claimRef.name,TAMANHO:.spec.capacity.storage,CLASSE:.spec.storageClassName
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

## Postgres do prod preso num nó morto

O nó do `postgres-0` caiu, o pod aparece em `Terminating` e o prod responde 503. O Kubernetes não cria outro `postgres-0` enquanto o antigo existir, e o volume `local-path` só existe naquele nó. Vale para um agente; se o nó é o `k3d-homelab-server-0`, a API do Kubernetes caiu junto, e só a primeira parte se aplica.

```bash
kubectl get nodes --context k3d-homelab
kubectl get pods -n tasks-prod -o wide --context k3d-homelab
docker ps -a --filter label=k3d.cluster=homelab --format '{{.Names}} {{.Status}}'
```

### O nó volta

É o caminho sem perda. Com o container do nó parado, religue:

```bash
docker start <NÓ>
bash scripts/post-reboot.sh
```

O pod preso some, e o StatefulSet cria outro no mesmo volume. Quanto demora está em [Perda de um nó](../medicoes.md#perda-de-um-nó).

### O nó não volta

Os passos abaixo põem o Postgres em outro nó, com um volume vazio, e restauram o último dump. **O que foi gravado depois do dump se perde.** Com as duas rodadas diárias em dia, são até 24 h 30 min ([Se o notebook se perder](../backup-dr.md#se-o-notebook-se-perder)). Só siga se o disco do nó se foi: enquanto o container existir, o `docker start` acima traz tudo.

Primeiro, tenha o dump em mãos. A lista de volumes abaixo diz em que nó está o `postgres-backups` do prod. Se ele está num nó vivo, copie o dump mais novo com os comandos de [Backup agendado](../backup-dr.md#backup-agendado), com `ns=tasks-prod` e até o `docker cp`; o `restore.sh` só entra no passo 3. Se está no nó morto, decifre o mais novo da [cópia fora do cluster](../backup-dr.md#cópia-fora-do-cluster).

A mesma lista mostra o que mais morava naquele disco. Guarde-a: os passos 4 e 5 dependem dela.

```bash
kubectl get pv --context k3d-homelab -o custom-columns='NÓ:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0],NAMESPACE:.spec.claimRef.namespace,PVC:.spec.claimRef.name,ESTADO:.status.phase'
```

| PVC no nó morto | O que acontece |
| --- | --- |
| `data-postgres-0` do prod | É o que os passos abaixo recriam |
| `postgres-backups` do prod | Os dumps que estavam nele se perdem; o passo 4 o recria vazio |
| `data-postgres-0` do dev | O Postgres do dev fica `Pending` até o nó voltar, e a API do dev fica sem banco. Os dados se perdem com o disco |
| `postgres-wal-archive` do dev | Vai junto com o disco, e com ele a volta do dev a um instante anterior |
| `storage-loki-0` | O Loki fica `Pending` e não recebe log. Os logs guardados se perdem com o disco |
| O do Prometheus | O Prometheus fica `Pending`: nenhum alerta é avaliado, e o histórico se perde com o disco |

1. Zere o StatefulSet e apague o objeto do nó. O `delete node` tira o nó do cluster, e o Kubernetes remove os pods dele sem esperar o kubelet, o que solta o `Terminating`. O disco do nó não é tocado:

   ```bash
   kubectl scale statefulset postgres -n tasks-prod --replicas=0 --context k3d-homelab
   kubectl delete node <NÓ> --context k3d-homelab
   kubectl wait --for=delete pod/postgres-0 -n tasks-prod --timeout=180s --context k3d-homelab
   ```

2. Apague o PVC, que aponta para o nó morto, e suba o Postgres vazio em outro nó. O PV antigo fica `Released`, porque é `Retain`:

   ```bash
   kubectl delete pvc data-postgres-0 -n tasks-prod --context k3d-homelab
   kubectl scale statefulset postgres -n tasks-prod --replicas=1 --context k3d-homelab
   kubectl rollout status statefulset/postgres -n tasks-prod --timeout=300s --context k3d-homelab
   ```

3. Restaure. O script para a API, troca as tabelas pelas do dump, recria o papel `tasks_app` e religa a API; ele pede o nome do namespace. Quando ele termina, o prod volta a atender:

   ```bash
   bash scripts/restore.sh tasks-prod <ARQUIVO.dump>
   bash scripts/backup-role.sh tasks-prod
   ```

4. **Só se o `postgres-backups` do prod estava no nó morto**, apague-o. Em outro nó ele continua bom, com o histórico de dumps, e o `delete` ficaria preso em `Terminating` enquanto existir o pod concluído do último backup:

   ```bash
   kubectl delete pvc postgres-backups -n tasks-prod --context k3d-homelab
   ```

   O Argo CD o recria no sync. Sincronize na revisão que já está no prod, para não promover nada junto:

   ```bash
   sha=$(kubectl get application tasks-prod -n argocd --context k3d-homelab -o jsonpath='{.status.history[-1:].revision}')
   bash scripts/prod-sync.sh "$sha"
   ```

5. Faça um backup do banco restaurado. O job também prova que o PVC de dumps monta:

   ```bash
   job=depois-da-troca-$(date +%Y%m%d-%H%M%S)
   kubectl create job "$job" --from=cronjob/postgres-backup -n tasks-prod --context k3d-homelab
   kubectl wait --for=condition=complete "job/$job" -n tasks-prod --timeout=300s --context k3d-homelab
   ```

   Os PVs novos nascem com `Delete`. Liste os do prod e ponha em `Retain` cada um que estiver `Bound`:

   ```bash
   kubectl get pv --context k3d-homelab -o custom-columns='PV:.metadata.name,NAMESPACE:.spec.claimRef.namespace,PVC:.spec.claimRef.name,POLÍTICA:.spec.persistentVolumeReclaimPolicy,ESTADO:.status.phase'
   kubectl patch pv <PV_NOVO> --context k3d-homelab -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
   ```

6. Com o disco do nó perdido mesmo, apague os PVs do prod que ficaram `Released`. O comando remove só o objeto do Kubernetes. Sem isso o `prod-preflight.sh` recusa a próxima promoção, porque exige exatamente os dois PVs do prod:

   ```bash
   kubectl delete pv <PV_ANTIGO> --context k3d-homelab
   git fetch origin
   bash scripts/prod-preflight.sh "$sha" k3d-homelab data-postgres-0,postgres-backups
   ```

   O `$sha` é o do passo 4; se ele não foi preciso, leia a revisão com a mesma consulta.

Se o nó reaparecer depois, o `docker start` o põe de volta no cluster. O Postgres do prod continua no nó novo, o que estava `Pending` volta com os dados, e o diretório antigo do prod segue no disco do nó, sem PV que aponte para ele.

O ensaio `tests/node-loss/run.sh` faz os dois caminhos no CI, este último com `docker kill` num agente e um dump tirado antes da queda.

## Restaurar um dump

```bash
bash scripts/restore.sh <NS> <ARQUIVO.dump>
```

Com a API parada e antes de apagar qualquer tabela, o `restore.sh` guarda o estado atual com o `backup.sh`, em `backups/` (ou em `BACKUP_DIR`), e mostra o caminho. Essa pasta não tem retenção, então o dump novo não apaga o que está sendo restaurado. Para desfazer o restore, aplique o dump guardado com o mesmo comando.

Antes de parar a API, o script pede ao cluster, em `--dry-run=server`, um pod igual ao dela. Sem internet ou com o policy-controller fora, o `tasks-prod` recusa pods novos, e a API parada não voltaria.

O `--clean` só apaga o que está no dump: se uma migração posterior a ele criou uma tabela, ela continua no banco, a migração refeita falha com `already exists`, e uma chave estrangeira dela para `tasks` faz o Postgres recusar o restore.

| Mensagem | Causa | O que fazer |
| --- | --- | --- |
| `o cluster recusou um pod igual ao da tasks-api em <NS>` | O webhook de imagem negou ou não respondeu, ou outra regra de admissão recusou o pod. Nada foi parado. Se a API já estava em zero e `REPLICAS=<n>` foi informado, o script só avisa e restaura | Ler o motivo na mensagem. Sem internet, religar a rede. Se o restore não pode esperar, usar a [quebra de vidro](../entrega.md#quebra-de-vidro) e repetir |
| `não foi possível ler <ARQUIVO> como um dump inteiro com a tabela tasks` | O `postgres-0` não respondeu (erro do `kubectl` logo acima), o arquivo está cortado ou corrompido, ou veio de um banco sem as migrations. Nada foi parado | Conferir o `postgres-0` antes de trocar de dump |
| `o dump do estado atual falhou; o restore não começou` | O `pg_dump` não terminou, ou o disco do notebook encheu e o dump saiu incompleto; a API voltou e o banco não mudou | Ver o erro logo acima. Se o banco está quebrado e não aceita dump, `SKIP_SAFETY_DUMP=1 bash scripts/restore.sh <NS> <ARQUIVO.dump>` restaura sem guardar o estado atual, que se perde |
| `a transação foi desfeita e o banco ficou como antes` | O `pg_restore` falhou. A sessão dele terminou e a tabela `tasks` tem o mesmo OID de antes | Corrigir o erro mostrado e repetir |
| `a transação foi confirmada: o banco tem os dados do dump, apesar do erro` | A conexão caiu ou o script foi interrompido (Ctrl-C) depois de o dump chegar ao pod, e o `pg_restore` foi até o fim. O script já rodou o `app-role.sh` | Conferir a contagem de tarefas. O script sai com erro mesmo assim |
| `não foi possível saber se o banco ficou com os dados antigos ou com os do dump` | O `postgres-0` não respondeu, a sessão do `pg_restore` seguiu aberta por 2 min, ou a tabela `tasks` não existia antes nem depois | Rodar no `postgres-0` as duas consultas que a mensagem mostra. Se o OID mudou, rodar `bash scripts/app-role.sh <NS>`, senão a API fica sem permissão nas tabelas |

## Recuperar o dev para um instante (PITR)

Só o `tasks-dev` arquiva WAL ([ADR 0020](../adr/0020-arquivamento-de-wal-e-pitr-no-dev.md)). Serve para erro lógico, como um `DELETE` sem `WHERE`, quando o dump das 21h já não tem os dados. Não serve para perda do notebook: o arquivo fica no mesmo disco do banco.

1. Escolha o instante com o relógio do banco, não o do Windows. O Docker Desktop roda numa VM, e o relógio dela pode divergir do host:

   ```bash
   kubectl exec postgres-0 -c postgres -n tasks-dev --context k3d-homelab -- psql -U postgres -d tasks -XAtc 'select now()'
   ```

   O instante precisa ter fuso (`2026-12-21 22:30:00.123456+00`) e vir antes do erro. A janela vai de 5 min depois da base mais antiga guardada até o último segmento arquivado.
2. A recuperação só para num instante se o arquivo tiver um commit depois dele. Para pedir um instante recente, force o commit e a troca de segmento no banco em uso e espere o arquivamento (até 60 s sem a troca; com ela, segundos):

   ```bash
   kubectl exec postgres-0 -c postgres -n tasks-dev --context k3d-homelab -- psql -U postgres -d tasks -XAtc 'select pg_current_xact_id()' -c 'select pg_switch_wal()'
   ```

3. Suba o Postgres temporário e veja a contagem de tarefas naquele instante. O banco em uso não é tocado; o pod `postgres-pitr` roda sem rede, lê o arquivo em modo somente leitura e some ao fim:

   ```bash
   bash scripts/pitr-restore.sh tasks-dev "<INSTANTE>"
   ```

   Repita com outros instantes até a contagem bater com o que se espera. O pod pede 0,5 CPU de limite, e um rollout da API com o job de backup no ar já usa os 4 da quota do dev: nesse caso o `kubectl apply` do pod `postgres-pitr` falha com `exceeded quota`; espere o rollout ou o backup terminar e rode de novo.
4. A troca do banco em uso é manual. Guarde o estado atual, gere o dump do instante certo e aplique com o `restore.sh`, que para a API, restaura em transação e repõe as permissões. Os comandos estão encadeados: se um falha, os seguintes não rodam.

   ```bash
   mkdir -p backups
   id=$(date +%Y%m%d-%H%M%S)
   job=pitr-antes-da-troca-$id
   dump=backups/tasks-dev-pitr-$id.dump
   kubectl create job "$job" --from=cronjob/postgres-backup -n tasks-dev --context k3d-homelab &&
     kubectl wait --for=jsonpath='{.status.conditions[0].type}' "job/$job" -n tasks-dev --context k3d-homelab --timeout=960s &&
     kubectl wait --for=condition=complete "job/$job" -n tasks-dev --context k3d-homelab --timeout=60s &&
     DUMP=$dump bash scripts/pitr-restore.sh tasks-dev "<INSTANTE>" &&
     bash scripts/restore.sh tasks-dev "$dump"
   ```

   O primeiro `kubectl wait` espera o job terminar, com sucesso ou não, e o segundo só passa com sucesso. Se o primeiro passa e o segundo dá `timed out`, o backup falhou: veja `kubectl logs "job/$job" -n tasks-dev --context k3d-homelab`.

   O que foi gravado depois do instante se perde. O dump do job fica em `postgres-backups` e permite desfazer a troca.

### Volume de dados perdido

Se o `data-postgres-0` foi apagado ou recriado, o banco novo tem outro `system_identifier` e o arquivo do banco antigo continua em `/wal-archive/<identificador antigo>`. O `pitr-restore.sh` olharia o diretório do banco novo, vazio. Liste os identificadores e recupere do antigo até o fim do arquivo:

```bash
kubectl exec postgres-0 -c wal-archiver -n tasks-dev --context k3d-homelab -- sh -c 'ls /wal-archive'
SYSID=<IDENTIFICADOR_ANTIGO> bash scripts/pitr-restore.sh tasks-dev latest
```

Com `SYSID` e `latest`, o script não consulta o banco em uso. Com um instante no lugar de `latest`, ele ainda precisa do banco em uso para normalizar o fuso; use `latest` se o banco novo ainda não está de pé. Para trocar o banco novo pelo recuperado, não use o passo 4: ele começa por um job de backup, que falha no volume novo, onde o papel `backup` ainda não existe. O `restore.sh` guarda o estado atual, e o `backup-role.sh` recria o papel para o backup das 21h:

```bash
mkdir -p backups
dump=backups/tasks-dev-pitr-$(date +%Y%m%d-%H%M%S).dump
SYSID=<IDENTIFICADOR_ANTIGO> DUMP=$dump bash scripts/pitr-restore.sh tasks-dev latest &&
  bash scripts/restore.sh tasks-dev "$dump" &&
  bash scripts/backup-role.sh tasks-dev
```

Depois de conferir os dados, apague o diretório antigo para liberar o disco do nó:

```bash
kubectl exec postgres-0 -c wal-archiver -n tasks-dev --context k3d-homelab -- sh -c 'rm -rf /wal-archive/<IDENTIFICADOR_ANTIGO>'
```

Erros do `pitr-restore.sh`:

| Mensagem | Causa | O que fazer |
| --- | --- | --- |
| `nenhuma base verificada em /wal-archive/<ID> termina antes de <instante>`, seguida de `identificadores no arquivo` | O instante vem antes de completar 5 min da base mais antiga guardada (2 bases, uma a cada 24 h; o motivo dos 5 min está na [ADR 0020](../adr/0020-arquivamento-de-wal-e-pitr-no-dev.md#decisão)), ou o diretório do banco em uso não é o que tem os dados (volume recriado) | Escolher um identificador da lista e repetir com `SYSID=<ID>`; se nenhum serve, usar um dump de `postgres-backups` |
| `AVISO: base <X> recusada` | Um arquivo da base mudou ou não pôde ser lido depois de ela ser aceita; a recuperação tenta a base anterior | Se terminou, o resultado vale: conferir a linha `base:` e a contagem. Olhar o disco do nó: o arquivo de WAL e o banco ficam no mesmo |
| `nenhuma base que serve para <instante> passou no pg_verifybackup` | Todas as bases que servem estão corrompidas | Usar um dump de `postgres-backups` |
| `recovery ended before configured recovery target was reached` | Nenhum commit arquivado depois do instante, ou um segmento anterior a ele falta no arquivo | Passo 2 e repetir. Se continuar, rodar com `latest`, que mostra o segmento que falta |
| `lacuna no arquivo: o segmento <X> falta ou está corrompido` | Com `latest`, a recuperação parou antes do último segmento que havia no arquivo | Para ficar com o que vem antes da lacuna, repetir com `ALLOW_GAP=1 bash scripts/pitr-restore.sh <NS> latest`, que mostra um `AVISO` com o segmento que falta e o último commit recuperado. O que veio depois só volta por um dump |
| `<ARQUIVO> já existe e pode ser de outra recuperação` | O arquivo de `DUMP=` é de uma execução anterior | Escolher outro nome |
| `o pod postgres-pitr já existe` | Execução anterior interrompida ou `KEEP=1` | `kubectl delete pod postgres-pitr -n tasks-dev --context k3d-homelab` |

## Arquivamento de WAL falhando ou cheio (dev)

O `archive_command` que falha deixa o `pg_wal` do banco crescer. Com escrita a cada minuto, são 16 MiB por minuto, ou 1 GiB a cada 64 min. O `local-path` não aplica o 1 Gi do PVC, então o `pg_wal` cresce até encher o disco do nó, e aí o Postgres para com `PANIC`. Não há alerta: o repositório não tem `postgres_exporter`, então a verificação é manual. O contêiner `wal-archiver` registra `ERRO archive_command está falhando` e `ERRO arquivo acima do orçamento` e `ERRO ... só resta uma base` no log, que o Alloy envia ao Loki como o dos outros pods (label `container="wal-archiver"`):

```bash
kubectl logs postgres-0 -c wal-archiver -n tasks-dev --context k3d-homelab --tail=20
kubectl exec postgres-0 -c postgres -n tasks-dev --context k3d-homelab -- psql -U postgres -XAtc 'select archived_count, failed_count, last_failed_time, last_archived_time from pg_stat_archiver'
kubectl exec postgres-0 -c postgres -n tasks-dev --context k3d-homelab -- sh -c 'ls /var/lib/postgresql/18/docker/pg_wal | wc -l; du -sk /wal-archive'
```

| Sintoma | Causa | O que fazer |
| --- | --- | --- |
| `last_failed_time` maior que `last_archived_time` e o log do `postgres` com o erro do `gzip` ou do `sync` (`No space left on device`, por exemplo) | O disco do nó encheu | Liberar espaço no nó; o PostgreSQL tenta de novo sozinho |
| `ERRO arquivo acima do orçamento com uma base só` | Uma base e o WAL desde ela passam de `ARCHIVE_CAPACITY_MB` | O arquivador faz uma base nova na próxima rodada e descarta o que ficou para trás; se repetir, subir o orçamento e o PVC |
| `ERRO base <X> está no futuro` | O relógio do nó adiantou durante uma base e voltou, ou está atrasado agora | Comparar `kubectl exec -n tasks-dev postgres-0 -c wal-archiver --context k3d-homelab -- date -u` com a hora certa. Atrasado: acertar o relógio, e o `ERRO` some. Certo: a base serve para `latest`, mas até o relógio passar dela não sai outra; para voltar às bases diárias, trocar em `/wal-archive/<ID>/base` o nome dela pela hora atual (`AAAAMMDDTHHMMSSZ`) |
| `ERRO sem espaço para duas bases e uma nova` ou `ERRO base nova falhou e só resta uma base verificada` | A base mais antiga saiu para abrir espaço e a nova falhou no `pg_basebackup` ou no `pg_verifybackup` (o `walctl.sh` tenta de novo em 15 min) | Ler o log logo acima do `ERRO`, corrigir a causa e esperar a base nova; enquanto isso a janela de recuperação é a de uma base só |
| `AVISO arquivo de outro identificador (<ID>, <N> KiB)` | Um diretório de um banco anterior (volume recriado) fica no PVC. O arquivador não o apaga nem o conta no orçamento | Recuperar o que precisar dele (seção anterior) e apagar com `rm -rf /wal-archive/<ID>` pelo contêiner `wal-archiver` |
| `failed_count` sobe, o log do `postgres` só diz `archive command failed with exit code 1` e o disco tem espaço | O segmento já existe no arquivo com outro conteúdo (o `archive.sh` não sobrescreve). Acontece se dois bancos usam o mesmo `system_identifier`, por exemplo um volume de dados restaurado de uma cópia física antiga | Mover o diretório `/wal-archive/<ID>` do identificador e deixar o arquivador fazer outra base |

Para pausar o arquivamento de propósito, o PostgreSQL aceita `archive_command` vazio, mas o `pg_wal` passa a crescer: faça só por minutos.
