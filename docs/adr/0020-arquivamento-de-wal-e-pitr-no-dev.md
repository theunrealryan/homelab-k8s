# 0020. Arquivamento de WAL e recuperação para um instante no dev

Status: Aceita

Data: 2026-12-21

> Atualizada depois (24/12/2026): os 64 min até o `PANIC`, na seção Disco, são o tempo para o `pg_wal` crescer 1 GiB. O `local-path` não aplica o 1 Gi do PVC de dados, então o Postgres só para quando o disco do nó enche.

## Contexto

O backup é um `pg_dump` por dia, às 21h ([ADR 0011](0011-backup-agendado-com-restore-verificado.md)), então o RPO é de 24 h. Um `DELETE` errado às 20h perde o dia inteiro: o dump mais novo é o da noite anterior. O Postgres consegue voltar a um instante qualquer se guardar o WAL e uma cópia física de partida (PITR).

A mudança entra só no dev. O prod passa pelo dev antes ([ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md)), e `k8s/base` e o overlay do prod não mudam: o `kubectl kustomize k8s/overlays/prod` rendeu 802 linhas com o mesmo sha256 (`971e30a8…`) na `origin/main` e na branch.

## Decisão

Um componente Kustomize, `k8s/components/wal-archive/`, incluído só por `k8s/overlays/dev`.

- O StatefulSet ganha `archive_mode=on`, `archive_timeout=60`, `checkpoint_timeout=60` e `archive_command=sh /wal-scripts/archive.sh %p %f`, por `args` do contêiner. O `archive_mode` só muda com o servidor reiniciando.
- O `archive.sh` comprime o segmento com `gzip`, grava num arquivo temporário do mesmo diretório, faz `sync` do arquivo, cria o nome final com `ln` (que falha se ele existir) e faz `sync` do diretório. Se o segmento já está arquivado com o mesmo conteúdo, sai com 0, como a [documentação](https://www.postgresql.org/docs/18/continuous-archiving.html) manda fazer depois de uma queda entre o arquivamento e o registro dele. Se o conteúdo difere, sai com 1 e nunca sobrescreve.
- O arquivo fica no PVC `postgres-wal-archive` (2 Gi, com `Prune=false,Delete=false` como o `postgres-backups`), separado do `data-postgres-0`, em `/wal-archive/<system_identifier>/wal` e `…/base`. O identificador no caminho impede que um volume de dados recriado, que recomeça no segmento `000000010000000000000001`, colida com o WAL do banco anterior. O diretório de um identificador que não é o do banco em uso nunca é apagado pelo `walctl.sh` e não conta no orçamento: se o volume de dados se perde, esse diretório é a única cópia do banco que se perdeu, e uma regra por idade ou por orçamento o apagaria justo quando faz falta. O `wal-archiver` registra um `AVISO` por diretório assim quando inicia, com o tamanho, e a remoção é manual ([runbook](../runbooks/backup.md#arquivamento-de-wal-falhando-ou-cheio-dev)).
- Um contêiner `wal-archiver` no mesmo pod roda `walctl.sh` a cada 60 s: faz um `pg_basebackup` em formato plain (`-Xs -c fast`) quando não há base ou a mais nova passa de 24 h, confere com `pg_verifybackup` e só então dá o nome final (`AAAAMMDDTHHMMSSZ`). Guarda 2 bases. Apaga só o WAL de nome menor que o segmento inicial do `backup_label` da base mais antiga guardada. Registra `ERRO` no log se o `pg_stat_archiver` mostra uma falha mais nova que o último sucesso. Lê o `system_identifier` uma vez e o guarda em `/tmp`: trocar o volume de dados exige recriar o pod, e o contêiner volta junto. A rodada comum, de 60 s, só confere se a base mais nova venceu as 24 h e não executa nenhum cliente do Postgres. A cada 10 rodadas ela consulta o banco (`pg_isready` e um `psql` que traz o identificador e o estado do `archive_command`) e faz a manutenção (poda de bases e WAL, `du` e `find`). Cada rodada roda num subshell, para que um erro de expansão não derrube o contêiner e deixe o pod `NotReady`; o estado entre rodadas fica em `/tmp`.
- A autenticação é o socket Unix do próprio pod, compartilhado com o `wal-archiver` pelo `emptyDir` `run`. O `pg_hba.conf` da imagem tem `local replication all trust`, então não há papel novo, Secret novo, linha nova no `pg_hba.conf` nem NetworkPolicy nova. O `wal-archiver` conecta como `postgres` por esse socket, e a fronteira de confiança é o pod: o contêiner `postgres` já aceita qualquer papel por esse socket sem senha ([ADR 0007](0007-senhas-do-postgres-pelo-terraform-write-only.md)), então um papel `REPLICATION` não isolaria nada.
- `scripts/pitr-restore.sh <namespace> <instante|latest>` cria o pod `postgres-pitr` com a mesma imagem do StatefulSet. O pod não tem rede (cai na `default-deny`), monta o arquivo em modo somente leitura, copia a base mais nova que termina antes do instante para um `emptyDir`, recupera com `recovery_target_time` e `archive_mode=off`, mostra `count(*)` de `tasks` e é apagado. `DUMP=<arquivo>` grava um `pg_dump` do banco recuperado, e `KEEP=1` mantém o pod. `SYSID=<identificador>` escolhe o diretório do arquivo em vez do identificador do banco em uso, e `latest` no lugar do instante recupera até o fim do arquivo a partir da base mais nova: com os dois, o script nem consulta o banco em uso, que pode ter sido recriado. Se o diretório não tem base, o pod lista os identificadores do arquivo com a base mais recente de cada um. A troca do banco em uso é manual e usa o `restore.sh` ([runbook](../runbooks/backup.md#recuperar-o-dev-para-um-instante-pitr)).
- O instante vem do `now()` do banco, com fuso. O script recusa instante sem fuso e normaliza o valor pelo próprio banco. O relógio do Windows não entra: o Docker Desktop roda numa VM e o relógio dela pode divergir.

### archive_timeout

O `archive_timeout=60` fecha um segmento 60 s depois da última troca, se houve atividade. A [documentação](https://www.postgresql.org/docs/18/runtime-config-wal.html) diz que valores de um minuto ou por aí costumam ser razoáveis. O que ainda não saiu do `pg_wal` para o arquivo é, no máximo, o que foi gravado nos últimos 60 s mais o tempo de comprimir e gravar o segmento: o RPO é de 61 s, para quem perde o volume de dados e mantém o arquivo. Medido no CI (run 50951000940), sem forçar a troca: 55,2 s entre o commit e o segmento arquivado.

O custo de encurtar é o segmento forçado, que tem 16 MiB mesmo quase vazio. Medido com a imagem do repositório: um segmento de 16 MiB de zeros vira 16.303 bytes com `gzip` no nível padrão, e os segmentos quase vazios do teste ficaram em 16,4 a 22,6 KB. O nível 1 deu 73.204 bytes, pior que o padrão. Com atividade em todo minuto, são 1.440 segmentos por dia, 22,7 MiB. Com 10 s seriam 8.640 e 136 MiB por dia, para uma janela que o cenário de erro lógico não pede.

### checkpoint_timeout

Quem confere o `archive_timeout` é o checkpointer. Logo depois de o servidor iniciar, a primeira espera dele é o `checkpoint_timeout` inteiro, 300 s no padrão. No dev, em 22/12/2026, o Postgres reiniciou às 05:53:19 UTC, uma escrita foi feita às 05:53:30 e o segmento só foi arquivado às 05:58:19; o seguinte saiu 60 s depois. Sem o `checkpoint_timeout=60`, o RPO logo após um reinício era de 5 min. Uma base tirada nesse intervalo acorda o checkpointer, e por isso o `from-scratch`, que tira uma base assim que o banco sobe, não mostrava o atraso.

O `tests/pitr/restart-rpo.sh` sobe a imagem com os `args` do overlay do dev, reinicia, grava e exige o arquivamento em até 75 s, no job `postgres-check`. Com o padrão de 300 s, falha; com 60 s, arquivou em 59 s em duas rodadas.

### Disco

Medido no Docker, com a imagem do repositório: a base de um banco recém-criado ocupa 47.876 KiB (46,8 MiB, 16 MiB deles de `pg_wal`). 100 mil linhas de `tasks` geraram 19.788.184 bytes de WAL (198 bytes por linha) e 6,06 MB depois do `gzip` (61 bytes por linha, razão de 0,31).

O pico do arquivo, logo antes de a base nova entrar e a mais velha sair, é `2 bases + 2 dias de WAL`:

| Linhas gravadas por dia | WAL comprimido por dia | Pico do arquivo |
| --- | --- | --- |
| 1 mil | 22,7 MiB (só os segmentos forçados) | 139 MiB |
| 100 mil | 28,5 MiB | 151 MiB |
| 1 milhão | 80,9 MiB | 255 MiB |
| 10 milhões (116 por segundo, o dia todo) | 604 MiB | 1.302 MiB |

A conta usa a base de 47 MiB, 22,7 MiB de segmentos forçados por dia e 61 bytes por linha. O orçamento de 1.536 MiB (`ARCHIVE_CAPACITY_MB`, 75% do PVC) comporta até 12 milhões de linhas por dia. O teto físico é maior: um segmento cheio e incompressível a cada minuto seria 22,5 GiB por dia, a partir de 273 KiB/s sustentados, e nenhum PVC de 2 Gi aguenta isso por capacidade.

O `local-path` não aplica o tamanho do PVC: o volume é um diretório do nó, e `df` mostra o disco do nó. Por isso o limite é do próprio `walctl.sh`, que mede só o diretório do identificador em uso com `du` a cada 10 rodadas e, acima do orçamento, descarta a base mais antiga e o WAL que só ela precisava, até sobrar uma. Se uma base e o WAL desde ela já passam do orçamento, ele registra `ERRO` e faz uma base nova na rodada seguinte (no mínimo 1 h depois da anterior), o que permite apagar o WAL anterior. O estouro possível entre duas medições é 10 min de escrita: a folga de 512 MiB cobre até 0,85 MiB/s de WAL comprimido. No Docker, com o orçamento de 1.536 MiB e 3 bases de 47 MiB, o `walctl.sh` manteve as 2 mais novas e apagou os segmentos anteriores ao inicial da mais antiga. Com 2 bases e orçamento de 40 MiB, derrubou o arquivo para 1 base e registrou o `ERRO`.

O diretório de outro identificador fica fora dessa conta e do descarte, então ele ocupa o disco do nó sem limite; a escolha é de propósito, e o `AVISO` do início lembra de apagá-lo à mão quando já não faz falta. Para abrir uma base nova, a mais antiga só é descartada se a nova não couber no orçamento junto com as duas, e nesse caso o `walctl.sh` registra `ERRO`, porque se a nova falhar só resta uma base; o mesmo `ERRO` sai quando uma base nova falha e só resta uma. A base nova precisa existir enquanto as duas antigas ainda estão no disco, então a sobra mínima do orçamento é o tamanho de uma base (47 MiB aqui). Se o `archive_command` falha mesmo assim (disco do nó cheio ou segmento já arquivado com outro conteúdo, por exemplo), o `pg_wal` cresce no volume de dados de 1 Gi até o `PANIC`: com escrita a cada minuto, cada segmento forçado ocupa 16 MiB e o volume dura cerca de 64 min. O `wal-archiver` registra `ERRO archive_command está falhando`, e o [runbook](../runbooks/backup.md#arquivamento-de-wal-falhando-ou-cheio-dev) traz as consultas. O repositório não tem `postgres_exporter`, então não há métrica nem alerta novos; o `pg_stat_archiver` fica à mão no banco.

### Quota do dev

Somando o `wal-archiver` (requests 20m e 64Mi, limits 250m e 128Mi), o limite de CPU do contêiner `postgres` fixado em 750m (requests e limite de memória como na base) e o pod `postgres-pitr` (requests 100m e 128Mi, limits 500m e 512Mi), com o Postgres, a API e o job de backup no ar ao mesmo tempo:

| Recurso | Uso | Quota |
| --- | --- | --- |
| `requests.cpu` | 320m | 1 |
| `requests.memory` | 512Mi | 1Gi |
| `limits.cpu` | 3,5 | 4 |
| `limits.memory` | 1.920Mi | 3Gi |
| `pods` | 4 | 8 |

O `limits.cpu` é o que aperta: a `LimitRange` do dev dá 1 CPU de limite a quem não declara. O Postgres e o arquivador somam 1 CPU (0,75 e 0,25), o mesmo que o contêiner `postgres` tinha sozinho, e o `postgres-pitr` declara 0,5. Um rollout da API soma o pod extra do `maxSurge`, e o pior caso que a [ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md) promete caber é esse rollout com o job de backup no ar: API 1 + API nova 1 + Postgres 0,75 + arquivador 0,25 + backup 1 = 4,0 de 4. O `initContainer` `migrate` não entra na conta: o limite efetivo de um pod é o maior entre a soma dos contêineres e o maior `initContainer`, e os dois valem 1. O `tests/pitr/quota.sh` refaz essa soma com os objetos vivos (Deployment, StatefulSet, CronJob, `LimitRange` e `ResourceQuota`) no passo `pitr no dev` e falha se passar da quota. Sem o 750m, a mesma conta dava 4,25. O `postgres-pitr` junto com esse rollout e o backup somaria 4,5 e não cabe: a quota recusa o pod com `exceeded quota`, e o runbook manda esperar. A quota não foi alterada.

## Alternativas

| Opção | Por que não |
| --- | --- |
| `CronJob` de base backup com papel `REPLICATION` e senha | O `pg_hba.conf` da imagem só tem `replication` para socket e loopback. No Docker, um `pg_basebackup` de outro contêiner com a senha certa recebeu `no pg_hba.conf entry for replication connection`, embora o `psql` com a mesma senha entrasse. Pediria `hba_file` próprio, um Secret novo no Terraform, uma regra de NetworkPolicy do job ao Postgres e um papel criado fora do initdb, para dar a um job o que o socket do pod já dá |
| pgBackRest, WAL-G ou Barman | Outra ferramenta para entrar na imagem atestada ([ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)), com configuração própria. `pg_basebackup`, `pg_verifybackup` e três scripts de shell cobrem o dev |
| Operador (CloudNativePG) | A [ADR 0002](0002-postgres-em-statefulset-sem-operador.md) reserva o operador para réplica e failover |
| Base em tar com `gzip` | O `pg_verifybackup` só confere o WAL de backups plain; em tar exige `--no-parse-wal`. A base plain fica 47 MiB, e a compressão não ajuda no pior caso (dados já incompressíveis) |
| `pg_dump` mais vezes por dia | Reduz o RPO, mas não restaura a um instante e o custo cresce com o tamanho do banco |

## Consequências

- O `kubectl apply -k k8s/overlays/dev` reinicia o `postgres-0`: o template do StatefulSet muda e o `archive_mode` só vale depois de reiniciar. A API não muda e não reinicia; a readiness dela cai enquanto o banco volta. Como referência, a troca da imagem do Postgres ([ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)) deixou o dev 27,9 s com sondas falhando. O apply cria o PVC e o ConfigMap `postgres-wal-archive`, e o primeiro base backup (47 MiB) sai na primeira rodada do `wal-archiver` depois que o banco aceita TCP.
- Mudar qualquer script do componente muda o hash do ConfigMap e reinicia o `postgres-0`, como acontece com o ConfigMap `postgres-initdb`.
- A janela de recuperação vai da base mais antiga guardada (24 a 48 h) até o último segmento arquivado. Um instante anterior à base mais antiga recusa a recuperação; o dump diário continua cobrindo o resto.
- Um instante depois do último commit arquivado também falha, com `recovery ended before configured recovery target was reached`. Na primeira versão do teste, o instante tomado depois do `DELETE` caiu nisso, no Docker. O teste agora faz um commit (`pg_current_xact_id()`) e força a troca de segmento depois de registrar o instante, e o script imprime a instrução quando vê o erro.
- O arquivo fica no mesmo disco do banco e do notebook. Reduz a perda por erro lógico e por perda do volume de dados; não reduz a perda da máquina, que continua coberta só pelo dump diário e pela cópia fora do cluster ([ADR 0012](0012-copia-do-backup-fora-do-cluster-com-age.md)), com RPO de 24 h se a chave do age existir fora do notebook.
- O `wal-archiver` conecta como superusuário por socket. Um contêiner comprometido no pod já teria esse acesso pelo contêiner `postgres`.
- Medido no run 50951000940 (commit `4760945`), job `from-scratch`: 3 tarefas, 5 criadas (8), instante do banco registrado, 55,2 s de espera pelo arquivamento natural, `DELETE` (3), um commit e `pg_switch_wal()`. A recuperação até o instante anterior ao `DELETE` mostrou 8 tarefas e a posterior mostrou 3, as duas em 4 s (do `kubectl apply` do pod até ele ficar pronto), com `failed_count` do `pg_stat_archiver` em 0 antes e depois. O passo levou 100 s (278 s a 378 s do script) e o job inteiro 485 s, contra 368 s, 393 s, 403 s e 388 s nos quatro runs de `from-scratch` com sucesso que o antecederam. O acréscimo do componente é o passo, 100 s, dos quais 55,2 s são a espera do `archive_timeout`; o orçamento do job para ele era de 180 s. Antes do componente, o mesmo teste falhou no run 50947540862 (commit `4bd2bc1`), com `o StatefulSet postgres de tasks-dev não tem o contêiner wal-archiver`.
- Volume de dados perdido: o passo `volume novo do postgres no dev` do `from-scratch` apaga o PVC `data-postgres-0` e o banco novo nasce com outro `system_identifier`. Em seguida, `SYSID=<identificador antigo> pitr-restore.sh tasks-dev latest` recuperou do arquivo antigo as mesmas tarefas que o banco tinha antes de o volume ser apagado (run 50981595000: 3 tarefas, esperado 3, em 9 s no total; o segundo comando, com um `SYSID` errado, falhou e listou o identificador antigo). O passo espera a primeira base do banco antigo antes de apagar o volume: sem a espera, o volume era apagado menos de um minuto depois do dev subir, o arquivo antigo não tinha base e a recuperação falhava. Nesse run o job `from-scratch` levou 505 s (o passo `pitr no dev`, 109 s), contra 485 s no run 50951000940. Antes da correção, o mesmo passo falhou com `instante inválido: 'latest'` (run 50975167420), porque o script só olhava o identificador do banco em uso. A recuperação do arquivo antigo vale até o último segmento arquivado, e o desligamento limpo do Postgres arquiva o segmento em uso.
- Throttling do `wal-archiver`: com o limite de 250m, 70% dos períodos de CFS do contêiner estavam estrangulados (33 de 47 em 6 rodadas, 919 ms de CPU, 153 ms por rodada), porque cada rodada abria mais de 20 processos em rajada (`psql` duas vezes, `pg_isready`, `ls`, `du`, `find`, `sed`, `awk`). Medido no Docker, com a imagem do repositório, `--cpus 0.25` e `cpu.stat`: depois de a rodada passar a executar um só `date` e ler o estado de arquivos, 10 rodadas (600 s) deram 5 períodos estrangulados em 29 (17%, 180 ms de CPU, 18 ms por rodada); as rodadas de manutenção, a cada 10, concentram o que sobra. Uma tentativa intermediária que só juntou as duas consultas e cortou processos ainda estrangulava 46% (12 de 26). O limite de CPU dos contêineres não mudou (750m e 250m), nem a quota.
- Memória do `wal-archiver`: o limite de 128Mi fica. O pico medido no dev foi 56 MiB em 2 h, com uma base tirada, e no Docker com `--memory 128m` o `memory.peak` ficou em 49,3 MiB com o `pg_basebackup` e o `pg_verifybackup` de uma base de 40 MiB. A soma de `limits.memory` do dev continua em 1.920Mi de 3Gi.
- No Docker, com o mesmo pod simulado por três contêineres, a mesma recuperação levou 3 s para cada instante e o `walctl.sh` encerrou em 0,28 s ao receber SIGTERM. Essa medida é com ele ocioso.
- Parada durante o base backup: o `walctl.sh` esperava a rodada terminar para atender ao sinal e, mesmo depois dela, dormia mais 60 s. Um pod apagado nesse intervalo gastava os 30 s de prazo e o contêiner recebia SIGKILL. No e2e do run 51664188677 (tentativa 1), o pod foi apagado 68 s depois de criado, quando sai o primeiro base backup, e o `/ready` levou 38,5 s para voltar; em 10 execuções fora desse intervalo levou de 10,1 a 11,0 s. No Docker, o `wal-archiver` parou em 31,3 s com saída 137 e o Postgres em 4,8 s. Agora o sinal interrompe a rodada: em três execuções, o `wal-archiver` parou em 0,9 a 1,8 s e o Postgres em 2,0 a 3,4 s. A base interrompida fica como `.partial-*`, e o pod seguinte a apaga e tira outra. A base que sai na poda também recebe esse nome antes de ser apagada, para uma parada no meio não deixar uma base incompleta com nome de válida. O `tests/pitr/stop-in-time.sh`, no job `postgres-check`, para os dois contêineres durante o primeiro base backup e exige que saiam sozinhos em até 15 s.

## Gatilho de revisão

Revisar quando o prod pedir RPO menor que 24 h: a promoção passa pelo dev, com período de observação, e por PR próprio. Nesse PR, o PVC precisa de `Prune=false,Delete=false` e o prod precisa de um destino para o arquivo fora do disco do nó, que este componente não oferece. Revisar também se o `postgres_exporter` entrar no cluster: aí `pg_stat_archiver_failed_count` e a idade do último segmento arquivado viram alerta.

Reversão: tirar `../../components/wal-archive` de `k8s/overlays/dev/kustomization.yaml` e aplicar. O `postgres-0` reinicia sem o arquivamento. O `kubectl apply -k` não remove o que saiu do overlay: apague o PVC `postgres-wal-archive` e o ConfigMap `postgres-wal-archive-<hash>` à mão, o que descarta o arquivo.
