# 0011. Backup agendado com restore verificado no próprio job

Status: Aceita. A cópia fora do cluster, tratada abaixo como trabalho futuro, foi feita na [ADR 0012](0012-copia-do-backup-fora-do-cluster-com-age.md)

Data: 2026-12-14

> Atualizada depois (15/12/2026): o `ttlSecondsAfterFinished` de 7 dias saiu do `jobTemplate`. Os jobs, agendados ou criados com `--from=cronjob`, pertencem ao CronJob, e os limites de histórico dele (3 com sucesso e 3 com falha) já os apagam; o TTL no job só competia com esses limites, como aponta a regra `job-ttl-seconds-after-finished` do kube-linter.

> Atualizada depois (20/12/2026): os PVs do `data-postgres-0` e do `postgres-backups` do `tasks-prod` passaram a ficar com `Retain`. O `Prune=false,Delete=false` do Argo CD só protege contra o Argo CD, e a StorageClass `local-path` cria PVs com `reclaimPolicy: Delete`, então `kubectl delete pvc` ou `kubectl delete ns tasks-prod` apagaria o volume junto. O `scripts/bootstrap.sh` aplica o patch num cluster novo, depois do primeiro backup do prod (o PVC `postgres-backups` só liga a um PV quando o primeiro pod do job o usa), e o `scripts/prod-preflight.sh` falha se algum PV do `tasks-prod` estiver com `Delete`. Apagar o PVC deixa o PV em `Released`, com os dados no nó; para ligá-lo a um PVC novo é preciso limpar o `spec.claimRef` do PV. O dev continua com `Delete`. O `Retain` não cobre `k3d cluster delete`: o PV do `local-path` vive dentro do container do nó k3d e some com ele ([ADR 0002](0002-postgres-em-statefulset-sem-operador.md)). Esse caso é o da cópia fora do cluster ([ADR 0012](0012-copia-do-backup-fora-do-cluster-com-age.md)).

> Atualizada depois (20/12/2026): a imagem do job passou a ser a do Postgres construída neste repositório e atestada pelo CI, a mesma do StatefulSet ([ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)). A imagem não tem o `gosu`, e o job já rodava como UID 999.

> Atualizada depois (24/12/2026): o `startingDeadlineSeconds` passou de 3600 para 82800, e o job espera o Postgres por até 600 s em vez de 30 tentativas. Em 23/12 o notebook foi desligado às 14h44 e só voltou no dia seguinte, às 11h03: a rodada das 21h se perdeu nos dois ambientes, e o alerta de 26 h avisou. Com 23 h de prazo, o CronJob cria a rodada perdida mais recente quando o cluster volta, até as 20h do dia seguinte. A última hora fica de fora para a recuperação não cair em cima da rodada das 21h. A espera cresceu porque, num boot, o job sobe junto com o banco e o DNS: naquele dia o CoreDNS ficou pronto 89 s depois do início do nó, e as duas tentativas do job, de uns 30 s cada, podiam acabar antes disso. Ao aplicar a mudança no dev, o CronJob criou a rodada perdida em 2 s, e ela terminou em 5 s com o restore conferido.

> Atualizada depois (24/12/2026): a retenção no cluster passou de 7 para 30 dumps. Se o banco perdesse dados sem ninguém notar, 7 rodadas bastavam para trocar todos os dumps bons por dumps do banco vazio, e cada backup manual antes de um sync encurtava esse prazo: em 24/12, os 7 dumps do prod iam só até 20/12. O espaço não limita, porque cada dump do prod tem uns 5 KB. No overlay do prod, o CronJob passou para a wave 3 do Argo CD: com a última rodada falhada ele fica `Degraded`, e na wave 0 isso barraria o sync antes do StatefulSet, mesmo que a correção do banco estivesse nele (lido na regra de saúde do Argo CD 3.6.6, não reproduzido).

## Contexto

O backup era manual (`scripts/backup.sh`), e o restore só tinha sido testado uma vez. Um dump que nunca foi restaurado não prova nada. O cluster roda num notebook que nem sempre está ligado, e não há armazenamento fora do cluster por enquanto.

## Decisão

- CronJob por ambiente, às 21h de `America/Belem`, com `concurrencyPolicy: Forbid`, `startingDeadlineSeconds: 82800`, `activeDeadlineSeconds: 900` e `backoffLimit: 1`.
- Mesma imagem do Postgres, fixada pelo mesmo digest, porque ela já tem `pg_dump`, `pg_restore` e `initdb`, e no prod já é admitida pela política de imagem. Não há imagem só para o job.
- O job grava o dump como `.partial` no PVC `postgres-backups`, sobe um Postgres efêmero no `/tmp` do pod, restaura o `.partial` e conta as linhas. Só um dump restaurado recebe o nome final, e restore com erro faz o job falhar. Ficam os 30 dumps mais recentes.
- Papel `backup` com `pg_read_all_data`, criado por `scripts/backup-role.sh` (idempotente, como superuser, com a senha lida por stdin). A senha fica num Secret próprio do Terraform, porque mudar o `data_wo` do Secret `postgres` gera senhas novas para todas as chaves.
- NetworkPolicy própria para o pod do backup, só com saída para o Postgres e o DNS, e entrada no Postgres liberada para ele.
- Alertas de último sucesso há mais de 26 h, de CronJob criado há mais de 26 h sem nenhum sucesso e de job falhado nas últimas 26 h.

## Alternativas

- Backup manual com `scripts/backup.sh`: era o estado anterior, e o restore só tinha sido testado uma vez.
- Imagem própria para o job: não criada, porque a do Postgres já tem `pg_dump`, `pg_restore` e `initdb` e no prod já é admitida pela política de imagem.
- Reusar o Secret `postgres` para o papel `backup`: não adotado porque mudar o `data_wo` desse Secret gera senhas novas para todas as chaves.

## Consequências

- O kube-router demora para incluir o IP de um pod novo nas regras da NetworkPolicy. As duas primeiras execuções falharam com `Connection refused`, e o script passou a esperar o `pg_isready`.
- O papel `backup` não escreve nem cria objetos (testado com `INSERT` e `CREATE TABLE`).
- 500 mil linhas: dump de 14,6 MB e restore verificado em 4 s.
- O Postgres efêmero do restore roda num `emptyDir` de 512 MiB, com limite de memória de 512 MiB no container. O banco restaurado precisa caber nesse volume, que é menor que o PVC de 2 GiB do prod; quando o banco crescer perto disso, o `sizeLimit` sobe junto.
- O dump fica no mesmo cluster e no mesmo disco do banco. O backup protege contra erro lógico e contra perder o volume do Postgres, mas não contra perder o notebook. A cópia externa ficou para quando houvesse destino fora dele e foi feita na [ADR 0012](0012-copia-do-backup-fora-do-cluster-com-age.md).
- Com o notebook desligado às 21h, a rodada do dia roda quando o cluster volta, até as 20h do dia seguinte. Depois disso ela se perde, e o alerta de 26 h avisa.

Reversão: remover `postgres-backup.yaml` da `k8s/base/kustomization.yaml` e voltar a rodar `scripts/backup.sh` à mão.
