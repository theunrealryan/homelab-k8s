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

O ensaio abaixo levou 552 s no próprio notebook, com as ferramentas, o clone e a chave já no lugar. Ele fez à mão o que hoje é o `bootstrap.sh` do passo 1, mais os passos 2 e 3.

## Ensaio de recuperação do zero

O ensaio veio antes do `bootstrap.sh`: seguiu à mão os passos do "Subir do zero" daquela época num segundo cluster (`homelab-dr`), ao lado do principal, com state do Terraform vazio. Depois do prod no ar, os dumps mais recentes do OneDrive foram decifrados e restaurados com o `restore.sh` ([Cópia fora do cluster](#cópia-fora-do-cluster)).

A primeira tentativa travou no sync do prod, por três motivos que só aparecem num cluster vazio:

| Problema | Correção |
| --- | --- |
| O Argo CD subiu antes das CRDs do cert-manager e falhou com `unable to resolve parseableType` para o `Certificate` | `helm_release.argocd` passa a depender do cert-manager e do kube-prometheus-stack |
| O PVC `postgres-backups` (local-path, `WaitForFirstConsumer`) fica `Pending` até o primeiro job; o Argo trata PVC `Pending` como `Progressing` e não sai da wave 0 | Health check em Lua no `argocd-cm`: PVC do `local-path` em `Pending` e ainda sem nó escolhido conta como saudável; depois que o scheduler escolhe o nó, volta a ser `Progressing` até o bind |
| O HPA, na wave 0, apontava para o Deployment da wave 2 e ficou `Degraded`, o que derrubou o sync | PDB na wave 2, junto com o Deployment, e HPA na wave 3 |

Com as correções, do `k3d cluster create` ao backup do prod verificado:

| Etapa | Tempo acumulado |
| --- | --- |
| Cluster criado | 27 s |
| Terraform aplicado (28 recursos naquela versão) | 374 s |
| Dev no ar, papel `backup` criado, smoke HTTPS ok | 456 s |
| Primeiro sync do prod concluído pelo Argo | 538 s |
| Prod no ar, papel `backup`, smoke HTTPS ok | 539 s |
| Dumps do OneDrive restaurados (dev com 6 tarefas, prod com 0) | 541 s |
| Job de backup do prod com restore verificado | 552 s |

O Terraform ocupa 347 dos 552 s. O dump do prod tinha 0 tarefas, então o restore do prod conferiu o caminho e o esquema, não dados. O ensaio foi manual e único. O caminho repetível é o workflow `bootstrap`, num runner do GitHub, com um backup e um restore no dev no lugar dos dumps do OneDrive: roda em todo PR e todo push na `main` que mudam o que ele cobre. Há também um cron semanal, ainda sem execução registrada.

| | Valor |
| --- | --- |
| Perda máxima de dados (RPO) | Meta de 24 h no cluster e de 24 h 30 min, mais o envio, na cópia de fora, quando as duas rodadas diárias acontecem. O alerta sai quando o último dump, no cluster ou na pasta sincronizada, tem mais de 26 h. Se a máquina se perder, a meta só vale com a chave do age guardada fora dela, e hoje ela só existe no notebook ([Se o notebook se perder](#se-o-notebook-se-perder)) |
| Perda máxima no dev para erro lógico ou perda do volume de dados | 61 s, numa janela de 24 a 48 h, enquanto o disco do notebook sobrevive ([Arquivamento de WAL](#arquivamento-de-wal-e-recuperação-para-um-instante-dev)) |
| Tempo medido para reconstruir tudo com restore | 552 s no ensaio manual. O job `from-scratch` do workflow `bootstrap` levou de 692 s a 964 s (mediana de 826 s) nos 30 runs com sucesso de 25/12/2026, da 01:32 às 13:23 UTC, dos quais o passo do `bootstrap.sh` levou de 444 s a 535 s (mediana de 497 s). Antes de ganhar os testes de hoje, de 14/12 a 20/12/2026, ele levou de 220 s a 339 s (mediana de 272 s) em 51 runs com sucesso, de 58 em que rodou: 2 falharam e 5 foram canceladas |

## Backup e restore

`backup.sh` gera um `pg_dump` em formato custom dentro de `backups/`, que fica fora do Git, e o lê de volta inteiro antes de dar o nome final: com o disco do notebook cheio, o `kubectl exec` corta o arquivo e sai com 0. `restore.sh` lê o arquivo inteiro com `pg_restore -f -` e exige a tabela `tasks` nele, escala a API do namespace a zero, guarda o estado atual com o `backup.sh`, aplica o dump com `pg_restore --clean --if-exists --single-transaction`, mostra quantas tarefas ficaram e devolve a API ao número de réplicas que tinha. Fora do `tasks-dev`, pede que o nome do namespace seja digitado antes de começar (ou `CONFIRM=<namespace>` no ambiente). Se o Deployment já está em 0 réplicas, por causa de uma execução anterior que morreu, o script aborta, e `REPLICAS=<n>` informa o valor a restaurar. Se algum pod da API continua de pé 90 s depois da escala a zero, ele para antes do `pg_restore` e devolve as réplicas.

Os `DROP` e os `CREATE` vão numa transação só: se o restore falha no meio, o banco fica como estava. Num banco de teste em que o `CREATE TABLE` era rejeitado depois dos `DROP`, com `--exit-on-error` sozinho o banco ficou sem nenhuma tabela, e com `--single-transaction` as 6 tarefas continuaram lá. Uma conexão que cai depois de o dump chegar ao pod não interrompe o `pg_restore`, e por isso o script confere no banco se a transação foi desfeita ou confirmada. As mensagens e o que fazer em cada uma estão no [runbook](runbooks/backup.md#restaurar-um-dump).

No `tasks-dev`, com um dump do `backup.sh`, o script levou 18 s do começo ao fim, voltou com as 6 tarefas, e o smoke passou em seguida:

```bash
bash scripts/backup.sh tasks-prod
bash scripts/restore.sh tasks-prod backups/tasks-prod-<DATA>.dump
```

No `tasks-prod`, o restore deixa a API sem réplica enquanto roda. Nesse intervalo o Traefik responde 503 (`no available server`), que conta contra o SLO de disponibilidade ([SLOs](observabilidade.md#slos)), e com mais de 2 min sem réplica o `TasksApiNoReplicasAvailable` dispara, como `critical` no prod ([Roteamento de alertas](observabilidade.md#roteamento-de-alertas) mede esse caminho no dev). O 503 vem do `allowEmptyServices=true` com que o K3s instala o Traefik; sem essa opção, o Traefik não cria a rota para um Service sem endpoint, e a queda some das métricas do router.

O dump preserva o dono das tabelas, então o papel `tasks` precisa existir no destino. Num volume novo, o initdb do Postgres cria esse papel antes do restore. O `restore.sh` aplica o dump com `--no-acl`, porque um dump tirado depois da ADR 0018 carrega `GRANT ... TO tasks_app` e o restore abortaria num volume novo, onde o papel ainda não existe. Depois do `pg_restore`, ele roda o `app-role.sh`, que repõe os `GRANT` nas tabelas recriadas.

O papel `backup` também some com o volume, e o `restore.sh` só repõe o `tasks_app`. Num volume novo, rode `bash scripts/backup-role.sh <NS>` depois do restore, senão o próximo job de backup não autentica. O `restore.sh` sai com erro antes de parar a API se o Secret `postgres-api` não existe no namespace: sem ele o `app-role.sh` falharia depois de o `pg_restore` já ter sido confirmado.

O job `from-scratch` do workflow `bootstrap` exercita esse caminho no dev, com o Postgres num volume vazio ([Subir do zero](bootstrap.md#subir-do-zero)). O resultado está na [ADR 0018](adr/0018-api-com-papel-so-dml.md#consequências).

Teste no `tasks-dev`: 3 tarefas criadas, dump de 2,5 KB, as 3 apagadas pela API, restore. As 3 voltaram com os mesmos ids, a tabela continuou com dono `tasks` e a tarefa criada em seguida recebeu o id 5, o que mostra que a sequência também foi restaurada.

### Backup agendado

O CronJob `postgres-backup` roda todo dia às 21h (`America/Belem`) nos dois ambientes ([ADR 0011](adr/0011-backup-agendado-com-restore-verificado.md)). Ele grava o dump como `.partial` no PVC `postgres-backups`, restaura esse arquivo numa instância efêmera do Postgres dentro do próprio pod e compara a contagem de `tasks` com a da origem no mesmo snapshot (`pg_export_snapshot()`). Se os números diferem, o job falha. A contagem não compara o conteúdo; linha a linha, quem compara é o `verify-backup.sh`, rodado à mão. Escritas durante o dump não alteram a comparação: no dev, com 300 mil linhas e 400 inserts rodando durante o job, o snapshot tinha 300.043 linhas e o restore também. Só depois do restore o arquivo ganha o nome final. O `.partial` de um job morto é apagado pela rodada seguinte quando passa de 16 min, mais que os 900 s do `activeDeadlineSeconds`, para não apagar o de um job manual ainda vivo. Ficam os 30 dumps mais recentes.

O job conecta com o papel `backup`, que só tem `pg_read_all_data`. A senha fica no Secret `postgres-backup`, gerado pelo Terraform. O papel não vem do initdb, que só roda num volume vazio. Num ambiente novo, a ordem é `terraform apply` (cria o Secret), apply do overlay ou sync do Argo, esperar o `postgres-0` ficar pronto, `backup-role.sh` e um job manual:

```bash
bash scripts/backup-role.sh tasks-dev
kubectl create job backup-manual -n tasks-dev --from=cronjob/postgres-backup --context k3d-homelab
kubectl logs job/backup-manual -n tasks-dev --context k3d-homelab
```

Alertas: último sucesso há mais de 26 h, CronJob há 26 h sem nenhum sucesso, e job do CronJob falhado nas últimas 26 h ([runbook](runbooks/backup.md)). Com o notebook desligado às 21h, a rodada perdida roda quando o cluster volta, até as 20h do dia seguinte. Um job manual criado com `--from=cronjob` também limpa os alertas quando termina com sucesso.

Os dumps ficam no disco do nó do k3d que hospeda o volume. O job prefere um nó diferente do que tem o Postgres, para que a perda de um nó não leve o banco e os dumps juntos. A preferência só conta no primeiro job, que cria o volume; depois ele fica preso àquele nó. Se o volume do banco for recriado mais tarde, o Postgres pode cair no nó dos dumps, e nada os move de lá. Para restaurar um deles, copie com `docker cp` e use o `restore.sh` (no Git Bash, `MSYS_NO_PATHCONV=1` evita que o caminho do container vire caminho do Windows):

```bash
ns=tasks-dev
pv=$(kubectl get pvc postgres-backups -n $ns --context k3d-homelab -o jsonpath='{.spec.volumeName}')
node=$(kubectl get pv $pv --context k3d-homelab -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')
dir=$(kubectl get pv $pv --context k3d-homelab -o jsonpath='{.spec.local.path}')
f=$(MSYS_NO_PATHCONV=1 docker exec $node sh -c "ls -1r $dir/tasks-*.dump | head -1")
mkdir -p backups && MSYS_NO_PATHCONV=1 docker cp "$node:$f" "backups/$ns-$(basename $f)"
bash scripts/restore.sh $ns "backups/$ns-$(basename $f)"
```

No `tasks-dev`, o dump mais recente do PVC, copiado assim, voltou com as 6 tarefas, e o smoke passou em seguida.

As medidas do job estão na [ADR 0011](adr/0011-backup-agendado-com-restore-verificado.md#consequências).

### Arquivamento de WAL e recuperação para um instante (dev)

O `pg_dump` diário deixa até 24 h de perda. No `tasks-dev`, o componente `k8s/components/wal-archive` guarda também o WAL e bases físicas verificadas, e permite voltar a um instante das últimas 24 a 48 h, com RPO calculado de 61 s para quem perde o volume de dados. O prod não tem o componente. A decisão está na [ADR 0020](adr/0020-arquivamento-de-wal-e-pitr-no-dev.md), os números em [Medições](medicoes.md#arquivamento-de-wal-e-recuperação-no-dev) e os passos no [runbook](runbooks/backup.md#recuperar-o-dev-para-um-instante-pitr), que cobre também o volume de dados perdido e o [arquivamento falhando](runbooks/backup.md#arquivamento-de-wal-falhando-ou-cheio-dev), para o qual não há alerta. O arquivo fica no mesmo disco do notebook e não cobre a perda da máquina.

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

Cada pasta do destino (`tasks-dev`, `tasks-prod` e `terraform`) guarda em `recipient.sha256` o hash da chave pública usada nas cópias, sem contar comentários e fim de linha. Quando a chave em `AGE_RECIPIENTS_FILE` muda, a rodada seguinte cifra de novo os dumps que ainda estão no PVC e o state atual. A cópia anterior de cada um fica ao lado, com o sufixo `.chave-` e os 8 primeiros caracteres da impressão antiga; a retenção não a alcança, então apague à mão depois de abrir uma cópia com a chave nova. As cópias que já saíram da origem só abrem com a chave antiga: guarde a chave privada antiga enquanto elas existirem. A impressão nova só é gravada depois que a pasta inteira foi cifrada; uma troca interrompida recomeça na rodada seguinte.

Numa pasta sem `recipient.sha256`, a rodada toma as cópias existentes como da chave atual e não cifra nada de novo. Se a chave já tinha sido trocada antes, force a cifra do que ainda está na origem e rode o script de novo:

```bash
for d in tasks-dev tasks-prod terraform; do echo "$(date +%Y%m%d)-refazer" >"$OFFSITE_DIR/$d/recipient.sha256"; done
```

O script não abre os `.age` do destino, só consulta nome e tamanho. Um arquivo que o OneDrive deixou só na nuvem aparece no Git Bash com o tamanho real, conta como cópia presente e não é baixado.

Uma falha num namespace, num dump ou no state não impede o resto: o script a registra no log, termina com código 1 e não atualiza o `last-success` ([mensagens e o que fazer](runbooks/backup.md#offsitebackuptooold)). Para rodar sem copiar o state, defina `TF_STATE=` vazio. O script recusa um `OFFSITE_DIR` que não existe, para não gravar numa pasta fora da sincronização quando o OneDrive muda de lugar.

Ao fim de uma rodada sem falhas, o script grava no container do nó duas séries que o node-exporter lê: o horário da rodada e, por namespace, o do dump mais novo que está no destino. O `OffsiteBackupTooOld` dispara quando esse dump passa de 26 h, o que pega a tarefa que não rodou e também a que roda sem dump novo para copiar. O `OffsiteBackupMetricAbsent` dispara quando a série de um dos dois namespaces some por 1 h ([runbook](runbooks/backup.md#offsitebackupmetricabsent)). As duas regras olham a pasta local, e o envio dela para a nuvem fica com o cliente do OneDrive.

No Windows, uma tarefa agendada roda o script todo dia às 21h30, meia hora depois do CronJob, e só com o usuário logado e o Docker de pé. Com o notebook na bateria ela não inicia, e uma rodada perdida não é recuperada depois. O script copia o que já existe e espera até 60 min pelo cluster e pelo dump do dia de cada namespace; para não esperar, defina `WAIT_MINUTES=0`. A tarefa chama um wrapper local que exporta `OFFSITE_DIR` e o caminho do `age` e manda a saída para `task-output.log`:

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

- O dump do dev, decifrado do OneDrive, foi restaurado num container avulso em 6 s, contando a subida do Postgres. Voltou com 6 tarefas e id máximo 13, os mesmos números do banco vivo.
- O state decifrado teve o mesmo sha256 do original.
- O `tests/backup/run.sh` cobre o `restore.sh` e o `offsite-backup.sh` com `kubectl`, `docker` e `age` simulados, no job `manifests` do CI.
- Num diretório temporário, com o `age` de verdade e duas chaves descartáveis: a primeira rodada sobre cópias sem impressão da chave não cifrou nada; depois da troca, 2 dumps e o state passaram a abrir só com a chave nova, com o mesmo conteúdo da origem, e o dump que não estava mais na origem continuou abrindo com a antiga. Uma cópia de dump e a do state, zeradas à mão, voltaram na rodada seguinte.

### Upgrade de versão major

Ensaio de 18.7 para 19.0 num namespace descartável, com o 19 num PVC novo. A imagem do 18 em diante guarda os dados em `/var/lib/postgresql/<major>/docker`, então trocar só a tag sobre o mesmo PVC subiria um banco vazio em outro diretório. Antes de qualquer upgrade, confira os dois lados com `SHOW data_directory` e `SHOW data_checksums`. No ensaio, foram `18/docker` e `19/docker`, ambos com checksums ligados. O ensaio foi feito antes da imagem de uma camada: o `images/postgres/Dockerfile` fixa `PATH`, `PG_MAJOR` e `PGDATA` em 18 e, numa troca de major, os três mudam à mão ([ADR 0016](adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)).

O dump usa o cliente da versão nova, rodando no pod do 19, e vai direto para o `pg_restore`:

```bash
kubectl exec -n <NS> <POD_19> --context k3d-homelab -- sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h <SERVICO_18> -U postgres -d tasks -Fc | pg_restore -U postgres -d tasks --exit-on-error'
```

Com 500 mil linhas (63 MB), as 3 rodadas levaram 2,2 s, 2,4 s e 2,4 s. Contagem e `md5` de todas as linhas ficaram iguais nos dois lados, e o próximo id no 19 foi 500001, o que mostra que a identidade foi copiada. Com as escritas paradas durante a cópia, o RPO é zero e o RTO é a cópia mais a troca do serviço.

## Senhas do Postgres

O Terraform gera as senhas dos papéis `tasks`, `postgres` e `tasks_app` de cada ambiente. A do `tasks_app`, o papel da API, fica no Secret `postgres-api`, e o `scripts/app-role.sh <NS>` cria o papel e aplica a senha ([ADR 0018](adr/0018-api-com-papel-so-dml.md#decisão)). A ordem de subida está na mesma ADR, e a troca dessa senha no [runbook da API](runbooks/tasks-api.md#rotação-da-senha-do-tasks_app).

As senhas de `tasks` e `postgres` ficam no Secret `postgres` do namespace, por campo *write-only* ([ADR 0007](adr/0007-senhas-do-postgres-pelo-terraform-write-only.md)). O initdb usa as senhas só na primeira inicialização do volume, então trocar a senha exige mudar os papéis no banco.

Para trocar as senhas de um ambiente:

1. Subir o número do ambiente em `postgres_password_revisions` (`infra/terraform/variables.tf`), abrir PR e, depois do merge, rodar `terraform apply`. Anotar a `resourceVersion` do Secret `postgres` antes do `apply` e conferir que mudou, porque um `apply` que falha no meio pode deixar a senha antiga sem avisar ([Troca de senha](runbooks/platform.md#troca-de-senha)).
2. Aplicar as senhas novas nos papéis. O valor sai do Secret e entra no `psql` por stdin, sem aparecer na tela. O `SET log_min_error_statement` evita que um `ALTER ROLE` com erro grave a senha no log do Postgres. A API conecta como `tasks_app` e não precisa reiniciar. Só o initContainer `migrate` usa a senha de `tasks`: um pod criado entre o `terraform apply` e o `ALTER ROLE` falha no `migrate` e tenta de novo até o `ALTER ROLE` rodar.

```bash
ns=tasks-dev
{ printf '%s\n' "SET log_min_error_statement = panic;"
  kubectl get secret postgres -n "$ns" --context k3d-homelab -o go-template='\set app {{index .data "password" | base64decode}}{{"\n"}}\set su {{index .data "superuser-password" | base64decode}}{{"\n"}}'
  printf '%s\n' "ALTER ROLE tasks PASSWORD :'app';" "ALTER ROLE postgres PASSWORD :'su';"
} | kubectl exec -i -n "$ns" postgres-0 --context k3d-homelab -- psql -X -q -v ON_ERROR_STOP=1 -U postgres -d postgres >/dev/null
```

3. Rodar o `smoke.sh` do ambiente.

A senha do papel de backup fica no Secret `postgres-backup`. Para trocá-la, o mesmo passo 1 com `postgres_backup_password_revisions`, depois `bash scripts/backup-role.sh <NS>`.

O `pg_hba.conf` da imagem aceita conexões locais e por `127.0.0.1` sem senha. Para conferir a senha do Secret, conecte pelo IP do pod:

```bash
kubectl get secret postgres -n "$ns" --context k3d-homelab -o go-template='{{index .data "password" | base64decode}}' |
  kubectl exec -i -n "$ns" postgres-0 --context k3d-homelab -- sh -c 'read -r p || true; PGPASSWORD="$p" psql -X -h "$(hostname -i)" -U tasks -d tasks -tAc "select current_user"'
```
