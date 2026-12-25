# Backup, restore e recuperação do zero

[Voltar ao README](../README.md)

## Se o notebook se perder

Hoje a infraestrutura volta e as tarefas não. A cópia dos dumps está no OneDrive, mas a chave que os abre só existe no notebook. Com uma cópia da chave privada em outro lugar, as tarefas voltam também:

| | Chave só no notebook (hoje) | Chave também fora dele |
| --- | --- | --- |
| Cluster, add-ons, manifests e imagens | Voltam com o `bootstrap.sh`, do repositório e dos registries públicos | Igual |
| Tarefas do dev e do prod | Perdidas: os `.age` do OneDrive não abrem | Voltam do dump mais novo do OneDrive |
| Dados perdidos | Todos | O que foi gravado depois desse dump: até 24 h 30 min, mais o envio do OneDrive, quando as duas rodadas diárias acontecem, porque o dump sai às 21h e a cópia às 21h30. Cada cópia perdida soma um dia. Vale igual para o dev: a [recuperação por WAL](#arquivamento-de-wal-e-recuperação-para-um-instante-dev) dele usa um arquivo que fica no mesmo disco |
| Senhas, CA local, métricas e logs | O Terraform gera senhas e CA novas; o histórico do Prometheus e do Loki se perde | Igual |

O caminho de volta numa máquina nova, com os [pré-requisitos](bootstrap.md#pré-requisitos), o age, a pasta do OneDrive sincronizada e a chave em `<CHAVE>`:

1. Clonar o repositório e rodar `bash scripts/bootstrap.sh`.
2. Decifrar o dump mais novo de cada namespace e restaurar. No prod o script pede o nome do namespace:

   ```bash
   age -d -i <CHAVE> -o dev.dump <PASTA_SINCRONIZADA>/tasks-dev/<ARQUIVO>.dump.age
   age -d -i <CHAVE> -o prod.dump <PASTA_SINCRONIZADA>/tasks-prod/<ARQUIVO>.dump.age
   bash scripts/restore.sh tasks-dev dev.dump
   bash scripts/restore.sh tasks-prod prod.dump
   rm dev.dump prod.dump
   ```

3. Extrair a CA nova e rodar o smoke nos dois namespaces, como no [passo 8 do runbook de recriação](runbooks/recriar-cluster.md#8-conferir-e-religar).
4. Gerar a chave pública com `age-keygen -y`, refazer o wrapper local e criar a tarefa agendada ([Cópia fora do cluster](#cópia-fora-do-cluster)).

O ensaio abaixo fez os passos 1 a 3 à mão, no próprio notebook, em 552 s, com as ferramentas, o clone e a chave já no lugar.

## Ensaio de recuperação do zero

O ensaio veio antes do `bootstrap.sh`: seguiu à mão os passos do "Subir do zero" daquela época, que o script automatizou depois, num segundo cluster (`homelab-dr`, portas 9080, 9443 e 6551) ao lado do principal, a partir de um `git worktree` separado, com state do Terraform vazio e `-var kube_context=k3d-homelab-dr`. O nome, as portas e o contexto mudaram para os dois clusters rodarem juntos. O script fixa o contexto `k3d-homelab` e a porta 8443, e quem o roda sem mudança, num runner vazio, é o workflow `bootstrap`. Depois do prod no ar, os dumps mais recentes do OneDrive foram decifrados e restaurados com o `restore.sh` ([Cópia fora do cluster](#cópia-fora-do-cluster)).

A primeira tentativa travou no sync do prod, por três motivos que só aparecem num cluster vazio:

| Problema | Correção |
| --- | --- |
| O Argo CD subiu antes das CRDs do cert-manager e falhou com `unable to resolve parseableType` para o `Certificate` | `helm_release.argocd` passa a depender do cert-manager e do kube-prometheus-stack |
| O PVC `postgres-backups` (local-path, `WaitForFirstConsumer`) fica `Pending` até o primeiro job; o Argo trata PVC `Pending` como `Progressing` e não sai da wave 0 | Health check em Lua no `argocd-cm`: PVC do `local-path` em `Pending` e ainda sem nó escolhido conta como saudável; depois que o scheduler escolhe o nó, volta a ser `Progressing` até o bind |
| O HPA, na wave 0, apontava para o Deployment da wave 2 e ficou `Degraded`, o que derrubou o sync | PDB na wave 2, junto com o Deployment, e HPA na wave 3 |

Com as correções, do `k3d cluster create` ao backup do prod verificado. Além dos passos de subir o cluster, o ensaio decifrou os dumps com age e rodou o `restore.sh` em cada namespace:

| Etapa | Tempo acumulado |
| --- | --- |
| Cluster criado | 27 s |
| Terraform aplicado (28 recursos naquela versão) | 374 s |
| Dev no ar, papel `backup` criado, smoke HTTPS ok | 456 s |
| Primeiro sync do prod concluído pelo Argo | 538 s |
| Prod no ar, papel `backup`, smoke HTTPS ok | 539 s |
| Dumps do OneDrive restaurados (dev com 6 tarefas, prod com 0) | 541 s |
| Job de backup do prod com restore verificado | 552 s |

O Terraform ocupa 347 dos 552 s. O dump do prod tinha 0 tarefas, então o restore do prod conferiu o caminho e o esquema, não dados. O mesmo caminho roda no workflow `bootstrap.yml`, num runner do GitHub, com um backup e um restore no dev no lugar dos dumps do OneDrive: em todo PR e todo push na `main` que mudam o que ele cobre. Há também um cron semanal, ainda sem execução registrada. O ensaio foi manual e único; o caminho repetível é esse workflow. Com corte em 20/12/2026 às 20:55 UTC, dos 83 runs do workflow (14/12 a 20/12/2026, todos de `pull_request`), o job `from-scratch` rodou em 58: 51 passaram, 2 falharam e 5 foram canceladas. Nos 51 que passaram, ele levou de 220 s a 339 s, com mediana de 272 s, do início ao fim do job. Nos outros 25 runs o job foi pulado (24) ou o run foi cancelado antes de criar os jobs (1). Fonte: `gh api repos/theunrealryan/homelab-k8s/actions/runs/<ID>/jobs`, com `started_at` e `completed_at` do job.

| | Valor |
| --- | --- |
| Perda máxima de dados (RPO) | Meta de 24 h, quando as duas rodadas diárias acontecem: o CronJob às 21h e a cópia cifrada às 21h30, que só roda com o usuário logado e o Docker de pé. O cluster alerta quando o último dump tem mais de 26 h ([Backup agendado](#backup-agendado)). Fora do notebook, o alerta olha a idade do dump mais novo de cada namespace na pasta sincronizada e também dispara com 26 h ([Cópia fora do cluster](#cópia-fora-do-cluster)). Se a máquina se perder, a meta só vale com a chave do age guardada fora dela |
| Perda máxima no dev para erro lógico ou perda do volume de dados | 61 s (`archive_timeout` de 60 s mais o tempo de gravar o segmento), numa janela de 24 a 48 h ([Arquivamento de WAL](#arquivamento-de-wal-e-recuperação-para-um-instante-dev)). Vale enquanto o arquivo sobrevive: ele fica no mesmo disco do notebook, e a perda da máquina cai no caso de [Se o notebook se perder](#se-o-notebook-se-perder) |
| Tempo medido para reconstruir tudo com restore | 552 s no ensaio manual, com os passos acima. No workflow `bootstrap`, o job `from-scratch` levou de 220 s a 339 s (mediana de 272 s) em 51 runs de PR com sucesso, de 58 em que o job rodou (14/12 a 20/12/2026, corte às 20:55 UTC), com backup e restore no dev em vez dos dumps do OneDrive. Com os testes que o job ganhou depois, foram de 692 s a 964 s (mediana de 826 s) nos 30 runs com sucesso de 25/12/2026, da 01:32 às 13:23 UTC, dos quais o passo do `bootstrap.sh` levou de 444 s a 535 s (mediana de 497 s) |

## Backup e restore

`backup.sh` gera um `pg_dump` em formato custom dentro de `backups/`, que fica fora do Git. `restore.sh` escala a API do namespace a zero, espera os pods saírem, guarda o estado atual com o `backup.sh`, aplica o dump com `pg_restore --clean --if-exists --single-transaction`, mostra quantas tarefas ficaram e devolve a API ao número de réplicas que tinha. Lê esse número do Deployment e aborta antes de escalar se ele for 0, o que acontece quando uma execução anterior morreu sem o `trap` e deixou a API parada; `REPLICAS=<n>` no ambiente informa o valor a restaurar (no prod, o HPA deixa de ajustar um Deployment em 0 e o mínimo dele é 2). Sem isso, o restore seguinte terminava com código 0 e a API continuava fora do ar. Os `DROP` e os `CREATE` vão numa transação só: se o restore falha no meio, o Postgres desfaz tudo, o banco fica como estava e a API volta sobre os dados antigos. Para conferir, um event trigger num banco de teste do dev rejeitou o `CREATE TABLE` depois dos `DROP`: com `--exit-on-error` sozinho o banco ficou sem nenhuma tabela, com `--single-transaction` as 6 tarefas continuaram lá. Uma conexão que cai depois de o dump chegar ao pod não interrompe o `pg_restore`: num Postgres descartável, com 500.777 linhas e o cliente morto em 0,6 s, o banco confirmou o dump de 500.000 linhas. Por isso, quando o comando falha, o script espera a sessão do `pg_restore` terminar e compara o OID da tabela `tasks` com o de antes para dizer se a transação foi desfeita, foi confirmada ou não dá para saber ([runbook](runbooks/backup.md#restaurar-um-dump)). Fora do `tasks-dev`, pede que o nome do namespace seja digitado antes de começar (ou `CONFIRM=<namespace>` no ambiente). Antes de parar a API, confere o arquivo com `pg_restore --list`: um arquivo que não é dump encerra o script com a API no ar. Se algum pod da API continua de pé 90 s depois da escala a zero, ou se o `kubectl` falha ao conferir, o script para antes do `pg_restore` e devolve as réplicas. Com essa espera reduzida para 1 s numa cópia do script, ele parou em 5 s, com a API de volta e o banco com as mesmas 6 tarefas. No `tasks-dev`, com um dump do `backup.sh`, o script levou 18 s do começo ao fim, voltou com as 6 tarefas, e o smoke passou em seguida:

```bash
bash scripts/backup.sh tasks-prod
bash scripts/restore.sh tasks-prod backups/tasks-prod-<DATA>.dump
```

No `tasks-prod`, o restore deixa a API sem réplica enquanto roda. Nesse intervalo o Traefik responde 503 (`no available server`), que conta contra o SLO de disponibilidade ([SLOs](observabilidade.md#slos)), e com mais de 2 min sem réplica o `TasksApiNoReplicasAvailable` dispara, como `critical` no prod ([Roteamento de alertas](observabilidade.md#roteamento-de-alertas) mede esse caminho no dev). O 503 vem do `allowEmptyServices=true` com que o K3s instala o Traefik; sem essa opção, o Traefik não cria a rota para um Service sem endpoint, e a queda some das métricas do router.

O dump preserva o dono das tabelas, então o papel `tasks` precisa existir no destino. Num volume novo, o initdb do Postgres cria esse papel antes do restore. O `restore.sh` aplica o dump com `--no-acl`, porque um dump tirado depois da ADR 0018 carrega `GRANT ... TO tasks_app` e o restore abortaria num volume novo, onde o papel ainda não existe. Depois do `pg_restore`, ele roda o `app-role.sh`, que repõe os `GRANT` nas tabelas recriadas.

O papel `backup` também some com o volume, e o `restore.sh` só repõe o `tasks_app`. Num volume novo, rode `bash scripts/backup-role.sh <NS>` depois do restore, senão o próximo job de backup não autentica. O `restore.sh` sai com erro antes de parar a API se o Secret `postgres-api` não existe no namespace: sem ele o `app-role.sh` falharia depois de o `pg_restore` já ter sido confirmado.

O job `from-scratch` do workflow `bootstrap` exercita esse caminho no dev ([Subir do zero](bootstrap.md#subir-do-zero)). Depois do dump, ele escala o StatefulSet `postgres` a 0, apaga o PVC `data-postgres-0`, sobe o Postgres num volume vazio, sai com erro se `tasks_app` existir em `pg_roles` e só então roda o `restore.sh`, o `backup-role.sh` e um segundo job de backup, com outro nome. No run 50919918082 (commit `a9cfc66`), o log mostrou `papéis tasks_app em pg_roles antes do restore: 0`, `tarefas antes do backup: 3; depois do restore: 3`, `conexões da API como tasks_app: 1; como tasks: 0`, o segundo job com `restore verified, tasks=3 source=3` e o smoke do dev verde. O passo do volume novo levou 33 s (de 193 s a 226 s no log do script), contra 28 s, 37 s e 42 s do passo de backup e restore em três runs anteriores. O script inteiro terminou em 292 s, contra 288 s, 318 s e 327 s nesses três runs.

Teste no `tasks-dev`: 3 tarefas criadas, dump de 2,5 KB, as 3 apagadas pela API, restore. As 3 voltaram com os mesmos ids, a tabela continuou com dono `tasks` e a tarefa criada em seguida recebeu o id 5, o que mostra que a sequência também foi restaurada.

### Backup agendado

O CronJob `postgres-backup` roda todo dia às 21h (`America/Belem`) nos dois ambientes ([ADR 0011](adr/0011-backup-agendado-com-restore-verificado.md)). Ele grava o dump como `.partial` no PVC `postgres-backups`, restaura esse arquivo numa instância efêmera do Postgres dentro do próprio pod e conta as linhas de `tasks`. A contagem é comparada com a da origem no mesmo snapshot: uma sessão do `psql` abre uma transação `REPEATABLE READ`, exporta o snapshot com `pg_export_snapshot()` e conta as linhas, e o `pg_dump --snapshot` lê exatamente esse estado. Se o restore tem outro número, o job falha, mesmo com escritas durante o dump. No dev, com 300 mil linhas e 400 inserts rodando durante o job, o snapshot tinha 300.043 linhas e o restore também; os inserts que chegaram depois do snapshot ficaram para o próximo dump. Só depois do restore o arquivo ganha o nome final. Se o restore falhar, o job falha e o `.partial` é apagado. Um job morto por `activeDeadlineSeconds` ou por despejo não roda o `trap` de saída (o `sh` é o PID 1 do contêiner e ignora o SIGTERM sem um tratador), então o `.partial` ficava no PVC. Agora o script trata o TERM (o `pg_dump` e o `pg_restore` rodam em segundo plano com `wait`, senão o `sh` só trataria o sinal depois que eles terminassem) e, ao começar, apaga os `tasks-*.dump.partial` com mais de 16 min. O `concurrencyPolicy: Forbid` não impede um job manual (`kubectl create job --from=cronjob`) ao lado do agendado, e os dois montam o mesmo PVC; por isso o critério é a idade, maior que o `activeDeadlineSeconds` de 900 s, e não apagar todos: o `.partial` de um job vivo tem menos de 15 min. O `scripts/backup.sh` grava no disco local, não no PVC, e não entra nessa disputa. O `tests/backup/partial.sh` cobre os dois casos com `pg_dump` e `psql` simulados e roda no CI. Ficam os 30 dumps mais recentes.

O job conecta com o papel `backup`, que só tem `pg_read_all_data`. A senha fica no Secret `postgres-backup`, gerado pelo Terraform por campo *write-only*, separado do Secret `postgres` para que trocar uma senha não mexa nas outras. O papel não vem do initdb, porque o initdb só roda num volume vazio. Ele é criado por um script idempotente, que lê a senha do Secret por stdin e roda `psql` dentro do `postgres-0`. Num ambiente novo, a ordem é `terraform apply` (cria o Secret), apply do overlay ou sync do Argo, esperar o `postgres-0` ficar pronto, `backup-role.sh` e um job manual:

```bash
bash scripts/backup-role.sh tasks-dev
kubectl create job backup-manual -n tasks-dev --from=cronjob/postgres-backup --context k3d-homelab
kubectl logs job/backup-manual -n tasks-dev --context k3d-homelab
```

Alertas: último sucesso há mais de 26 h, CronJob há 26 h sem nenhum sucesso, e job do CronJob falhado nas últimas 26 h. O CronJob não roda com o notebook desligado. Quando o cluster volta, o `startingDeadlineSeconds` de 23 h dispara a rodada perdida mais recente, desde que ainda não sejam 20h do dia seguinte; as anteriores a ela não voltam ([ADR 0011](adr/0011-backup-agendado-com-restore-verificado.md)). Se nenhuma rodada terminar com sucesso, o alerta de 26 h avisa. Um job criado com `--from=cronjob` pertence ao CronJob e, quando termina, atualiza o `lastSuccessfulTime` dele: no dev, um job manual que terminou às 15:52:14 mudou o campo para 15:52:14. Então uma rodada manual com sucesso limpa os dois alertas de 26 h. O alerta de job falhado vale para qualquer job do CronJob, agendado ou manual, e some quando um job iniciado depois termina com sucesso.

O PVC `postgres-backups` usa o local-path, que só cria o volume quando um pod o monta (`WaitForFirstConsumer`). Até o primeiro job, ele fica `Pending`. A saúde padrão do Argo CD trata isso como `Progressing` e prendia o sync; um health check em Lua no `argocd-cm` conta como saudável o PVC do `local-path` em `Pending` que ainda não tem nó escolhido ([Ensaio de recuperação do zero](#ensaio-de-recuperação-do-zero)). O `tests/argocd-health/run.sh` cobre os quatro casos (Bound, Lost, Pending antes e depois da escolha do nó) com a mesma versão do Argo CD que o chart instala, e falha se as duas divergirem.

Os dumps ficam no disco do nó do k3d que hospeda o volume. Para restaurar um deles, copie com `docker cp` e use o `restore.sh` (no Git Bash, `MSYS_NO_PATHCONV=1` evita que o caminho do container vire caminho do Windows):

```bash
ns=tasks-dev
pv=$(kubectl get pvc postgres-backups -n $ns --context k3d-homelab -o jsonpath='{.spec.volumeName}')
node=$(kubectl get pv $pv --context k3d-homelab -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')
dir=$(kubectl get pv $pv --context k3d-homelab -o jsonpath='{.spec.local.path}')
f=$(MSYS_NO_PATHCONV=1 docker exec $node sh -c "ls -1r $dir/tasks-*.dump | head -1")
mkdir -p backups && MSYS_NO_PATHCONV=1 docker cp "$node:$f" backups/
bash scripts/restore.sh $ns "backups/$(basename $f)"
```

No `tasks-dev`, o dump mais recente do PVC, copiado assim, voltou com as 6 tarefas, e o smoke passou em seguida.

Medido:

- No dev, os dois primeiros jobs falharam com `Connection refused`. A NetworkPolicy libera o pod do backup, mas o kube-router ainda não tinha o IP do pod novo quando a primeira conexão saiu. O script passou a esperar o `pg_isready`, com 1 s entre as tentativas; no job seguinte, bastou 1 nova tentativa. O limite da espera é de 600 s, para cobrir também a subida depois de um boot.
- Com o papel `backup`, `SELECT` funciona, `INSERT` dá `permission denied for table tasks` e `CREATE TABLE` dá `permission denied for schema public`.
- Num Postgres 18 com 500 mil linhas (63 MB), o script gerou um dump de 14,6 MB e verificou o restore em 4 s, nas duas rodadas.

### Arquivamento de WAL e recuperação para um instante (dev)

O `pg_dump` diário deixa até 24 h de perda: um `DELETE` errado às 20h só volta ao dump da noite anterior. No `tasks-dev`, o componente `k8s/components/wal-archive` guarda o WAL e bases físicas verificadas e permite voltar a um instante ([ADR 0020](adr/0020-arquivamento-de-wal-e-pitr-no-dev.md)). O prod não tem o componente, e o `kubectl kustomize k8s/overlays/prod` ficou idêntico (802 linhas, mesmo sha256) antes e depois da mudança.

| Peça | O que faz |
| --- | --- |
| `archive_command` (`archive.sh`) | Comprime o segmento com `gzip`, grava num temporário, faz `sync`, cria o nome final com `ln` (nunca sobrescreve) e faz `sync` do diretório. Um segmento já arquivado com o mesmo conteúdo sai com 0; com conteúdo diferente, sai com 1 |
| `archive_timeout=60` | Fecha o segmento 60 s depois da última troca, se houve atividade. Um segmento quase vazio comprimido tem 16,3 a 22,6 KB, no máximo 1.440 por dia |
| `checkpoint_timeout=60` | Mantém o RPO depois de um reinício: com o padrão de 300 s, a primeira conferência do `archive_timeout` só acontece 5 min depois de o servidor subir |
| PVC `postgres-wal-archive` (2 Gi) | Separado do volume de dados. Caminho `/wal-archive/<system_identifier>/{wal,base}`; o identificador evita colisão quando o volume de dados é recriado |
| Contêiner `wal-archiver` | A cada 24 h, `pg_basebackup` pelo socket do pod, `pg_verifybackup` e só então o nome final. Guarda 2 bases e apaga só o WAL anterior ao segmento inicial da mais antiga. Orçamento de 1.536 MiB (`ARCHIVE_CAPACITY_MB`) medido com `du` só no diretório do banco em uso, porque o `local-path` não aplica o tamanho do PVC |
| `scripts/pitr-restore.sh` | Sobe o pod `postgres-pitr`, sem rede e com o arquivo somente leitura, recupera até o instante (ou até o fim do arquivo, com `latest`; se um segmento falta no meio, sai com erro), mostra a contagem de `tasks` e apaga o pod. `SYSID=<id>` escolhe o arquivo de um banco anterior, para o caso de o volume de dados ter sido perdido |

O `pg_basebackup` roda pelo socket do pod e como `postgres`: o `pg_hba.conf` da imagem aceita replicação local sem senha, então não há papel, Secret ou NetworkPolicy novos. Um `pg_basebackup` de outro contêiner, com a senha certa, recebeu `no pg_hba.conf entry for replication connection`.

O instante é o `now()` do banco, com fuso. O relógio do Windows não serve: o Docker Desktop roda numa VM. A recuperação só para num instante se o arquivo tiver um commit depois dele; num banco ocioso depois do erro, force `select pg_current_xact_id()` e `select pg_switch_wal()` antes. O passo a passo, com a troca manual do banco em uso, está no [runbook](runbooks/backup.md#recuperar-o-dev-para-um-instante-pitr).

Medido no job `from-scratch` (run 50951000940, commit `4760945`): 3 tarefas, 5 criadas (8), instante do banco registrado, `DELETE` (3), commit e `pg_switch_wal()`. A recuperação até o instante antes do `DELETE` contou 8 tarefas, e a posterior contou 3, cada uma em 4 s, sem falha do `archive_command`. O RPO medido, sem forçar a troca de segmento, foi de 55,2 s entre o commit e o segmento arquivado. O passo levou 100 s e o job 485 s, contra 368 s, 393 s, 403 s e 388 s nos quatro runs com sucesso anteriores. O teste falhou antes do componente no run 50947540862.

Crescimento do arquivo no pior caso, com a base de 47 MiB, 22,7 MiB por dia de segmentos forçados e 61 bytes de WAL comprimido por linha: 139 MiB de pico com mil linhas por dia, 255 MiB com um milhão e 1.302 MiB com dez milhões. Acima de 12 milhões de linhas por dia, o arquivador descarta a base mais antiga para ficar no orçamento. Se o `archive_command` falhar de qualquer jeito, o `pg_wal` cresce no volume de dados; o `wal-archiver` registra o erro e o [runbook](runbooks/backup.md#arquivamento-de-wal-falhando-ou-cheio-dev) lista as consultas. Não há alerta, porque o repositório não tem `postgres_exporter`.

Se o volume de dados se perde, o banco novo tem outro `system_identifier` e o arquivo do antigo continua no PVC do arquivo: o `walctl.sh` não apaga nem conta no orçamento o diretório de outro identificador, e `SYSID=<id> pitr-restore.sh <namespace> latest` recupera dele. No job `from-scratch`, o passo que apaga o volume do dev recuperou do arquivo antigo as mesmas tarefas que o banco tinha antes de o volume ser apagado (resultado e tempo no [ADR 0020](adr/0020-arquivamento-de-wal-e-pitr-no-dev.md)).

O arquivo fica no mesmo disco do notebook. Ele reduz a perda por erro lógico e por perda do volume de dados; a perda da máquina depende do dump diário, da cópia fora do cluster e de uma chave do age guardada fora dele ([Se o notebook se perder](#se-o-notebook-se-perder)).

### Cópia fora do cluster

O PVC fica no disco do notebook, junto com o banco. `scripts/offsite-backup.sh` roda no host, fora do cluster ([ADR 0012](adr/0012-copia-do-backup-fora-do-cluster-com-age.md)). Ele copia por `docker cp` os dumps que ainda não estão no destino, ou que estão lá com 0 byte, cifra cada um com [age](https://age-encryption.org) para uma chave pública e grava em `OFFSITE_DIR`. O `terraform.tfstate` vai junto, também cifrado, quando o hash muda ou quando a cópia dele sumiu ou está com 0 byte. Ficam os 90 mais recentes de cada tipo. Nenhuma credencial entra no cluster: o destino é uma pasta local que o cliente do OneDrive sincroniza.

```bash
mkdir -p ~/.config/homelab-k8s
age-keygen -o ~/.config/homelab-k8s/age-identity.txt
age-keygen -y ~/.config/homelab-k8s/age-identity.txt > ~/.config/homelab-k8s/age-recipient.txt
mkdir -p ~/OneDrive/homelab-backups
OFFSITE_DIR=~/OneDrive/homelab-backups bash scripts/offsite-backup.sh
```

A chave privada fica fora do repositório e da pasta sincronizada. No Windows, a ACL dela fica só com o usuário atual:

```bash
powershell.exe -NoProfile -Command '$f = Join-Path $env:USERPROFILE ".config\homelab-k8s\age-identity.txt"; $who = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name; icacls $f /inheritance:r /grant:r "${who}:F"'
```

Sem uma cópia da chave fora do notebook, os arquivos do OneDrive não servem para nada se o notebook se perder. Na pasta sincronizada, só os dois logs (`offsite-backup.log` e `task-output.log`), o `last-success`, o sha256 do state com o nome da cópia dele (`last.sha256`) e a impressão da chave pública (`recipient.sha256`) ficam em texto claro.

Cada pasta do destino (`tasks-dev`, `tasks-prod` e `terraform`) guarda em `recipient.sha256` o hash da chave pública usada nas cópias, sem contar comentários e fim de linha. Quando a chave em `AGE_RECIPIENTS_FILE` muda, a rodada seguinte cifra de novo os dumps que ainda estão no PVC e o state atual. A cópia anterior de cada um fica ao lado, com o sufixo `.chave-` e os 8 primeiros caracteres da impressão antiga, porque o script não tem como saber se alguém guarda a chave privada nova. A retenção não alcança esses arquivos: apague à mão depois de abrir uma cópia com a chave nova. Se a troca foi engano, a cópia com o sufixo é a que abre. As cópias que já saíram da origem continuam como estão e só abrem com a chave antiga; o script registra quantas são. Guarde a chave privada antiga enquanto elas existirem. A impressão nova só é gravada depois que a pasta inteira foi cifrada; uma troca interrompida recomeça na rodada seguinte.

Numa pasta sem `recipient.sha256`, como as criadas antes de o script gravar a impressão, a rodada toma as cópias existentes como da chave atual, registra `sem impressão da chave em <pasta>` e não cifra nada de novo. O script não tem como conferir isso, porque a chave privada não entra nele. Se a chave já tinha sido trocada antes, force a cifra do que ainda está na origem e rode o script de novo:

```bash
for d in tasks-dev tasks-prod terraform; do echo "$(date +%Y%m%d)-refazer" >"$OFFSITE_DIR/$d/recipient.sha256"; done
```

O script não abre os `.age` do destino, só consulta nome e tamanho. Um arquivo que o OneDrive deixou só na nuvem aparece no Git Bash com o tamanho real, conta como cópia presente e não é baixado.

Uma falha num namespace (PVC ausente, container do nó parado) ou no state não impede o resto: o script registra `falha em <ns>` ou `falha no state do Terraform` no log, termina com código 1 e não atualiza o `last-success`. Um dump que não copia, por estar vazio, por exemplo, também não segura os outros: ele aparece como `falha ao copiar <ns>/<dump>`, os mais novos seguem, e a rodada termina com código 1. State ausente ou vazio também é falha (`state do Terraform ausente ou vazio`): antes, o script o ignorava e atualizava o `last-success` e a métrica. Para rodar sem copiar o state, defina `TF_STATE=` vazio. Arquivos `.partial` de uma rodada interrompida são apagados na seguinte. O script recusa um `OFFSITE_DIR` que não existe, para não gravar numa pasta fora da sincronização quando o OneDrive muda de lugar, e um `KEEP` que não seja inteiro maior que zero.

Ao fim de uma rodada sem falhas, o script grava duas séries em `/var/lib/node-exporter/textfile/offsite_backup.prom`, dentro do container do nó (`METRICS_NODE`, padrão `k3d-homelab-server-0`): o horário da rodada e, por namespace, o horário do dump mais novo que está no destino, lido do nome do arquivo, sem contar os de 0 byte. A escrita vai para um arquivo temporário e termina num `mv`, para o coletor nunca ler um arquivo pela metade. O node-exporter lê o diretório pelo coletor textfile, montado por `hostPath` só de leitura. O `OffsiteBackupTooOld` dispara quando o dump mais novo de um namespace no destino passa de 26 h; assim pega a tarefa que não rodou e também a que roda sem dump novo para copiar. O `OffsiteBackupMetricAbsent` dispara quando a série do `tasks-dev` ou a do `tasks-prod` some por 1 h, o que inclui uma rodada só com o outro namespace, porque cada rodada regrava o arquivo inteiro ([runbook](runbooks/backup.md#offsitebackuptooold)). As duas regras olham a pasta local, e o envio dela para a nuvem fica com o cliente do OneDrive. O arquivo vive no container do nó e some quando o cluster é recriado; rodar a tarefa à mão logo depois evita o segundo alerta. Se a cópia terminar e só a escrita da métrica falhar, o script registra isso no log, deixa o `last-success` no horário antigo e termina com código 1.

No Windows, uma tarefa agendada roda o script todo dia às 21h30, meia hora depois do CronJob, e só com o usuário logado e o Docker de pé. Em 20/12/2026, `Get-ScheduledTask` mostrou `DisallowStartIfOnBatteries` e `StopIfGoingOnBatteries` ligados e `StartWhenAvailable` desligado: com o notebook na bateria a tarefa não inicia, se ele passar para a bateria durante a execução ela é interrompida, e uma rodada perdida (notebook desligado ou em suspensão às 21h30) não é recuperada depois. Se a tarefa começa antes de o Docker subir ou de o backup perdido ser refeito, o script copia o que já existe e espera até 60 min pelo cluster e pelo dump do dia de cada namespace (o que veio depois das 21h de Belém mais recentes); passado o prazo, registra `sem o dump do dia em <ns>`. Para não esperar, defina `WAIT_MINUTES=0`. A tarefa chama um wrapper local que exporta `OFFSITE_DIR` e o caminho do `age` e manda a saída para `task-output.log`:

```bash
MSYS_NO_PATHCONV=1 schtasks /Create /TN homelab-offsite-backup /SC DAILY /ST 21:30 /TR "\"C:\Program Files\Git\bin\bash.exe\" -l \"<WRAPPER>\"" /F
```

Restore sem o cluster, num Postgres avulso (no Linux, `-v "$PWD/dr:/dr:ro"` no lugar do `cygpath`):

```bash
mkdir -p dr
age -d -i ~/.config/homelab-k8s/age-identity.txt -o dr/dev.dump ~/OneDrive/homelab-backups/tasks-dev/<ARQUIVO>.dump.age
img=$(grep -ho 'ghcr.io/[^ ]*/postgres:[^ ]*@sha256:[0-9a-f]*' k8s/base/postgres-statefulset.yaml)
docker run -d --name dr-test -e POSTGRES_HOST_AUTH_METHOD=trust -v "$(cygpath -w "$PWD/dr"):/dr:ro" "$img"
until docker exec dr-test pg_isready -h 127.0.0.1 -U postgres; do sleep 1; done
docker exec dr-test createdb -U postgres tasks
MSYS_NO_PATHCONV=1 docker exec dr-test pg_restore -U postgres -d tasks --no-owner --no-acl --exit-on-error /dr/dev.dump
docker rm -f dr-test
rm -f dr/dev.dump && rmdir dr
```

O `.gitignore` ignora `dr/`, `*.dump`, `*.age` e `homelab-ca.crt`, para um dump decifrado ou o certificado da CA não entrarem num commit por engano.

Medido:

- A primeira execução cifrou 3 dumps (2 do dev, 1 do prod), de 3,5 KB cada, em arquivos `.age` de cerca de 5,2 KB. A segunda não copiou nada.
- A tarefa agendada, disparada com `schtasks /Run`, terminou com resultado 0.
- O dump do dev, decifrado do OneDrive, foi restaurado num container avulso em 6 s, contando a subida do Postgres. Voltou com 6 tarefas e id máximo 13, os mesmos números do banco vivo.
- O state decifrado teve o mesmo sha256 do original.
- O `tests/backup/run.sh` roda os dois scripts com `kubectl`, `docker` e `age` simulados, num diretório temporário, e roda no job `manifests` do CI. Antes das correções de 21/12/2026 ([#161](https://github.com/theunrealryan/homelab-k8s/pull/161)), 14 das 30 verificações de então falhavam: o restore com 0 réplicas terminava com 0 depois de escalar a API a 0 duas vezes, e a rodada sem state terminava com 0, gravando o `last-success` e a métrica. Com as correções, as 30 passaram, e as de state presente (cópia cifrada, sha256, dump, `last-success`, métrica) deram o mesmo resultado antes e depois.
- Com `default` (sem PVC) e `tasks-dev` na mesma rodada, num destino com espaço no nome e `KEEP=1`: o `tasks-dev` e o state foram copiados, a retenção deixou só o dump mais novo, o `.partial` deixado de propósito sumiu e o script terminou com código 1.
- Num diretório temporário, com o `age` de verdade e duas chaves descartáveis: a primeira rodada sobre cópias sem impressão da chave não cifrou nada; depois da troca, 2 dumps e o state passaram a abrir só com a chave nova, com o mesmo conteúdo da origem, e o dump que não estava mais na origem continuou abrindo com a antiga. Uma cópia de dump e a do state, zeradas à mão, voltaram na rodada seguinte.
- Um arquivo só na nuvem, criado com a API de arquivos em nuvem do Windows (a que o OneDrive usa) num diretório temporário e sem provedor para baixar o conteúdo, tem 5.200 bytes no `stat` do Git Bash e 0 byte em disco. O script o contou como presente e terminou com 0, e ele continuou com 0 byte em disco.
- Logo depois do apply que ligou o coletor, sem a série, o `OffsiteBackupMetricAbsent` ficou pending. A tarefa disparada com `schtasks /Run` copiou o state e 6 dumps, terminou com resultado 0 e gravou o mesmo horário do `last-success`. O Prometheus leu a série com 27 s de idade, e o alerta pendente saiu 1 min 25 s depois da gravação, sem disparar.

### Upgrade de versão major

Ensaio de 18.7 para 19.0 num namespace descartável, com o 19 num PVC novo. A imagem do 18 em diante guarda os dados em `/var/lib/postgresql/<major>/docker`, então trocar só a tag sobre o mesmo PVC subiria um banco vazio em outro diretório. Antes de qualquer upgrade, confira os dois lados com `SHOW data_directory` e `SHOW data_checksums`. No ensaio, foram `18/docker` e `19/docker`, ambos com checksums ligados. O ensaio foi feito antes da imagem de uma camada: o `images/postgres/Dockerfile` fixa `PATH`, `PG_MAJOR` e `PGDATA` em 18 e, numa troca de major, os três mudam à mão ([ADR 0016](adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)).

O dump usa o cliente da versão nova, rodando no pod do 19, e vai direto para o `pg_restore`:

```bash
kubectl exec -n <NS> <POD_19> --context k3d-homelab -- sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h <SERVICO_18> -U postgres -d tasks -Fc | pg_restore -U postgres -d tasks --exit-on-error'
```

Com 500 mil linhas (63 MB), as 3 rodadas levaram 2,2 s, 2,4 s e 2,4 s. Contagem e `md5` de todas as linhas ficaram iguais nos dois lados, e o próximo id no 19 foi 500001, o que mostra que a identidade foi copiada. Com as escritas paradas durante a cópia, o RPO é zero e o RTO é a cópia mais a troca do serviço.

## Senhas do Postgres

O Terraform gera as senhas dos papéis `tasks`, `postgres` e `tasks_app` de cada ambiente. A do `tasks_app`, o papel da API, fica no Secret `postgres-api` e a revisão dela está em `postgres_api_password_revisions`; o `scripts/app-role.sh <NS>` cria o papel (`CREATE ROLE` se faltar), aplica a senha do Secret com `ALTER ROLE` por stdin, como o `backup-role.sh`, e concede `SELECT`, `INSERT`, `UPDATE` e `DELETE` nas tabelas e `USAGE` e `SELECT` nas sequências, e deixa os privilégios padrão do papel `tasks` dar o mesmo acesso às tabelas futuras. Ele é idempotente e espera o `schema_migrations` existir.

Para levar a mudança a um ambiente que já existe, a ordem é `terraform apply` (cria o Secret `postgres-api`), `app-role.sh <NS>` e só então o apply do overlay ou o sync do Argo. O `app-role.sh` não afeta a API antiga. Sem o Secret, o pod novo fica em `CreateContainerConfigError`; sem o papel, o `/ready` do pod novo responde 503. Nos dois casos o `maxUnavailable: 0` mantém os pods antigos, e o rollout fica parado. Para trocar a senha do `tasks_app`, siga o [runbook da API](runbooks/tasks-api.md#rotação-da-senha-do-tasks_app): `terraform apply` com a revisão nova, `app-role.sh <NS>` e `rollout restart` da API, um logo depois do outro. Entre o `apply` e o `app-role.sh` o Secret já tem a senha nova e o banco ainda tem a antiga, e depois do `app-role.sh` os pods antigos só falham se precisarem abrir uma conexão nova antes do pod novo ficar pronto. O `restore.sh` também roda o `app-role.sh`.

As senhas de `tasks` e `postgres` ficam no Secret `postgres` do namespace, por campo *write-only* ([ADR 0007](adr/0007-senhas-do-postgres-pelo-terraform-write-only.md)). O initdb usa as senhas só na primeira inicialização do volume, então trocar a senha exige mudar os papéis no banco.

Para trocar as senhas de um ambiente:

1. Subir o número do ambiente em `postgres_password_revisions` (`infra/terraform/variables.tf`), abrir PR e, depois do merge, rodar `terraform apply`.
2. Aplicar as senhas novas nos papéis. O valor sai do Secret e entra no `psql` por stdin, sem aparecer na tela. O `SET log_min_error_statement` evita que um `ALTER ROLE` com erro grave a senha no log do Postgres. A API conecta como `tasks_app`, então o `ALTER ROLE tasks` não derruba as conexões dela e o `/ready` não depende dessa senha; a API não precisa reiniciar. Só o initContainer `migrate` usa a senha de `tasks`: um pod criado entre o `terraform apply` e o `ALTER ROLE` falha no `migrate` e tenta de novo até o `ALTER ROLE` rodar.

```bash
ns=tasks-dev
{ printf '%s\n' "SET log_min_error_statement = panic;"
  kubectl get secret postgres -n "$ns" --context k3d-homelab -o go-template='\set app {{index .data "password" | base64decode}}{{"\n"}}\set su {{index .data "superuser-password" | base64decode}}{{"\n"}}'
  printf '%s\n' "ALTER ROLE tasks PASSWORD :'app';" "ALTER ROLE postgres PASSWORD :'su';"
} | kubectl exec -i -n "$ns" postgres-0 --context k3d-homelab -- psql -X -q -v ON_ERROR_STOP=1 -U postgres -d postgres >/dev/null
```

3. Rodar o `smoke.sh` do ambiente.

O `pg_hba.conf` da imagem aceita conexões locais e por `127.0.0.1` sem senha. Para conferir a senha do Secret, conecte pelo IP do pod:

```bash
kubectl get secret postgres -n "$ns" --context k3d-homelab -o go-template='{{index .data "password" | base64decode}}' |
  kubectl exec -i -n "$ns" postgres-0 --context k3d-homelab -- sh -c 'read -r p || true; PGPASSWORD="$p" psql -X -h "$(hostname -i)" -U tasks -d tasks -tAc "select current_user"'
```
