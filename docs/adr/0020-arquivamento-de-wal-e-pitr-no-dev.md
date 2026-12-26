# 0020. Arquivamento de WAL e recuperação para um instante no dev

Status: Aceita

Data: 2026-12-21

## Contexto

O backup é um `pg_dump` por dia, às 21h ([ADR 0011](0011-backup-agendado-com-restore-verificado.md)), então o RPO é de 24 h. Um `DELETE` errado às 20h perde o dia inteiro: o dump mais novo é o da noite anterior. O Postgres consegue voltar a um instante qualquer se guardar o WAL e uma cópia física de partida (PITR).

A mudança entra só no dev. O prod passa pelo dev antes ([ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md)), e `k8s/base` e o overlay do prod não mudam.

## Decisão

Um componente Kustomize, `k8s/components/wal-archive/`, incluído só por `k8s/overlays/dev`.

- O StatefulSet ganha `archive_mode=on`, `archive_timeout=60`, `checkpoint_timeout=60` e `archive_command=sh /wal-scripts/archive.sh %p %f`, por `args` do contêiner. O `archive_mode` só muda com o servidor reiniciando.
- O `archive.sh` comprime o segmento com `gzip`, grava num arquivo temporário do mesmo diretório, faz `sync` do arquivo, cria o nome final com `ln` (que falha se ele existir) e faz `sync` do diretório. Se o segmento já está arquivado com o mesmo conteúdo, sai com 0, como a [documentação](https://www.postgresql.org/docs/18/continuous-archiving.html) manda fazer depois de uma queda entre o arquivamento e o registro dele. Se o conteúdo difere, sai com 1 e nunca sobrescreve.
- O arquivo fica no PVC `postgres-wal-archive` (2 Gi, com `Prune=false,Delete=false` como o `postgres-backups`), separado do `data-postgres-0`, em `/wal-archive/<system_identifier>/wal` e `…/base`. O identificador no caminho impede que um volume de dados recriado, que recomeça no segmento `000000010000000000000001`, colida com o WAL do banco anterior. O diretório de um identificador que não é o do banco em uso nunca é apagado pelo `walctl.sh` e não conta no orçamento: se o volume de dados se perde, esse diretório é a única cópia do banco que se perdeu, e uma regra por idade ou por orçamento o apagaria justo quando faz falta. O `wal-archiver` registra um `AVISO` por diretório assim quando inicia, com o tamanho, e a remoção é manual ([runbook](../runbooks/backup.md#arquivamento-de-wal-falhando-ou-cheio-dev)).
- Um contêiner `wal-archiver` no mesmo pod roda `walctl.sh` a cada 60 s: faz um `pg_basebackup` em formato plain (`-Xs -c fast`) quando não há base ou a mais nova passa de 24 h, confere com `pg_verifybackup` e só então dá o nome final (`AAAAMMDDTHHMMSSZ`). Guarda 2 bases. Apaga só o WAL de nome menor que o segmento inicial do `backup_label` da base mais antiga guardada. Registra `ERRO` no log se o `pg_stat_archiver` mostra uma falha mais nova que o último sucesso. Lê o `system_identifier` uma vez e o guarda em `/tmp`: trocar o volume de dados exige recriar o pod, e o contêiner volta junto. A rodada comum, de 60 s, só confere se a base mais nova venceu as 24 h e não executa nenhum cliente do Postgres. A cada 10 rodadas ela consulta o banco (`pg_isready` e um `psql` que traz o identificador e o estado do `archive_command`) e faz a manutenção (poda de bases e WAL, `du` e `find`). Cada rodada roda num subshell, para que um erro de expansão não derrube o contêiner e deixe o pod `NotReady`; o estado entre rodadas fica em `/tmp`.
- A autenticação é o socket Unix do próprio pod, compartilhado com o `wal-archiver` pelo `emptyDir` `run`. O `pg_hba.conf` da imagem tem `local replication all trust`, então não há papel novo, Secret novo, linha nova no `pg_hba.conf` nem NetworkPolicy nova. O `wal-archiver` conecta como `postgres` por esse socket, e a fronteira de confiança é o pod: o contêiner `postgres` já aceita qualquer papel por esse socket sem senha ([ADR 0007](0007-senhas-do-postgres-pelo-terraform-write-only.md)), então um papel `REPLICATION` não isolaria nada.
- `scripts/pitr-restore.sh <namespace> <instante|latest>` cria o pod `postgres-pitr` com a mesma imagem do StatefulSet. O pod não tem rede (cai na `default-deny`), monta o arquivo em modo somente leitura, copia a base mais nova que termina pelo menos 300 s antes do instante (`CLOCK_MARGIN_S`) para um `emptyDir`, recupera com `recovery_target_time` e `archive_mode=off`, mostra `count(*)` de `tasks` e é apagado. `DUMP=<arquivo>` grava um `pg_dump` do banco recuperado, e `KEEP=1` mantém o pod. `SYSID=<identificador>` escolhe o diretório do arquivo em vez do identificador do banco em uso, e `latest` no lugar do instante recupera até o fim do arquivo a partir da base mais nova: com os dois, o script nem consulta o banco em uso, que pode ter sido recriado. Se o diretório não tem base, o pod lista os identificadores do arquivo com a base mais recente de cada um. A troca do banco em uso é manual e usa o `restore.sh` ([runbook](../runbooks/backup.md#recuperar-o-dev-para-um-instante-pitr)).
- O instante vem do `now()` do banco, com fuso. O script recusa instante sem fuso e normaliza o valor pelo próprio banco. O relógio do Windows não entra: o Docker Desktop roda numa VM e o relógio dela pode divergir.
- Os 300 s existem porque a base leva no nome a hora do relógio. Se ele recua entre um commit e o fim da base, a base parece anterior ao instante e já contém dados de depois dele, e o Postgres não acusa: ele só compara com o instante os commits que reaplica do WAL. O maior salto já visto neste ambiente foi de [2 min 15 s](../medicoes.md#problemas-encontrados). O custo é usar a base anterior, ou recusar se não houver outra, quando o instante cai nos primeiros 5 min depois de uma base.

### Valores escolhidos

- `archive_timeout=60`: fecha um segmento 60 s depois da última troca, se houve atividade, e limita o RPO a cerca de 61 s, pela conta, para quem perde o volume de dados e mantém o arquivo. A [documentação](https://www.postgresql.org/docs/18/runtime-config-wal.html) diz que valores de um minuto ou por aí costumam ser razoáveis. Com 10 s, os segmentos forçados passariam de 22,7 para 136 MiB por dia, para uma janela que o cenário de erro lógico não pede ([medição](../medicoes.md#rpo-e-tamanho-dos-segmentos)).
- `checkpoint_timeout=60`: quem confere o `archive_timeout` é o checkpointer, e a primeira espera dele depois de o servidor iniciar é o `checkpoint_timeout` inteiro. Com o padrão de 300 s, o RPO logo após um reinício era de 5 min ([medição](../medicoes.md#rpo-logo-depois-de-um-reinício)).
- Orçamento de 1.536 MiB (`ARCHIVE_CAPACITY_MB`, 75% do PVC): o `local-path` não aplica o tamanho do PVC, então o limite é do próprio `walctl.sh`. Acima dele, o script descarta a base mais antiga e o WAL que só ela precisava, até sobrar uma. O diretório de outro identificador fica fora da conta e do descarte ([conta e limites](../medicoes.md#disco-do-arquivo-de-wal)).
- CPU do `postgres` em 750m e do `wal-archiver` em 250m: somam 1 CPU, o que o `postgres` tinha sozinho, e a quota do dev não muda. O pior caso, um rollout da API com o job de backup no ar, dá 4,0 de 4 CPUs, e o `tests/pitr/quota.sh` refaz essa soma com os objetos vivos no CI. Com o rollout e o backup no ar, o pod `postgres-pitr` levaria a soma a 4,5: a quota o recusa, e o runbook manda esperar um dos dois terminar ([soma](../medicoes.md#soma-da-quota-do-dev)).

## Alternativas

| Opção | Por que não |
| --- | --- |
| `CronJob` de base backup com papel `REPLICATION` e senha | O `pg_hba.conf` da imagem só tem `replication` para socket e loopback. No Docker, um `pg_basebackup` de outro contêiner com a senha certa recebeu `no pg_hba.conf entry for replication connection`, embora o `psql` com a mesma senha entrasse. Pediria `hba_file` próprio, um Secret novo no Terraform, uma regra de NetworkPolicy do job ao Postgres e um papel criado fora do initdb, para dar a um job o que o socket do pod já dá |
| pgBackRest, WAL-G ou Barman | Outra ferramenta para entrar na imagem atestada ([ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)), com configuração própria. `pg_basebackup`, `pg_verifybackup` e três scripts de shell cobrem o dev |
| Operador (CloudNativePG) | A [ADR 0002](0002-postgres-em-statefulset-sem-operador.md) reserva o operador para réplica e failover |
| Base em tar com `gzip` | O `pg_verifybackup` só confere o WAL de backups plain; em tar exige `--no-parse-wal`. A base plain fica 47 MiB, e a compressão não ajuda no pior caso (dados já incompressíveis) |
| `pg_dump` mais vezes por dia | Reduz o RPO, mas não restaura a um instante e o custo cresce com o tamanho do banco |

## Consequências

- O `kubectl apply -k k8s/overlays/dev` reinicia o `postgres-0`: o template do StatefulSet muda e o `archive_mode` só vale depois de reiniciar. A API não muda e não reinicia; a readiness dela cai enquanto o banco volta. O apply cria o PVC e o ConfigMap `postgres-wal-archive`, e o primeiro base backup (47 MiB) sai na primeira rodada do `wal-archiver` depois que o banco aceita TCP.
- Mudar qualquer script do componente muda o hash do ConfigMap e reinicia o `postgres-0`, como acontece com o ConfigMap `postgres-initdb`.
- A janela de recuperação vai de 5 min depois da base mais antiga guardada (24 a 48 h) até o último segmento arquivado. Um instante anterior a isso recusa a recuperação; o dump diário continua cobrindo o resto.
- Um instante depois do último commit arquivado também falha, com `recovery ended before configured recovery target was reached`. Na primeira versão do teste, o instante tomado depois do `DELETE` caiu nisso, no Docker. O teste agora faz um commit (`pg_current_xact_id()`) e força a troca de segmento depois de registrar o instante, e o script imprime a instrução quando vê o erro.
- O arquivo fica no mesmo disco do banco e do notebook. Reduz a perda por erro lógico e por perda do volume de dados; não reduz a perda da máquina, que continua coberta só pelo dump diário e pela cópia fora do cluster ([ADR 0012](0012-copia-do-backup-fora-do-cluster-com-age.md)), com RPO de 24 h se a chave do age existir fora do notebook.
- Se o `archive_command` falha, o `pg_wal` cresce no volume de dados até encher o disco do nó. Não há alerta, porque o repositório não tem `postgres_exporter`; o `wal-archiver` registra `ERRO` no log.
- O `wal-archiver` conecta como superusuário por socket. Um contêiner comprometido no pod já teria esse acesso pelo contêiner `postgres`.
- Se o volume de dados se perde, o arquivo do banco antigo continua no PVC e a recuperação por `SYSID` vale até o último segmento arquivado. O `from-scratch` refaz essa recuperação e a de um `DELETE` errado a cada run ([medição](../medicoes.md#recuperação-no-from-scratch)).
- O `wal-archiver` interrompe a rodada quando recebe o sinal de parada, para o pod não gastar os 30 s de prazo. Uma base interrompida fica como `.partial-*`, e o pod seguinte a apaga e tira outra. A base que sai na poda também recebe esse nome antes de ser apagada, para uma parada no meio não deixar uma base incompleta com nome de válida ([medição](../medicoes.md#cpu-memória-e-parada-do-wal-archiver)).

## Gatilho de revisão

Revisar quando o prod pedir RPO menor que 24 h: a promoção passa pelo dev, com período de observação, e por PR próprio. Nesse PR, o PVC precisa de `Prune=false,Delete=false` e o prod precisa de um destino para o arquivo fora do disco do nó, que este componente não oferece. Revisar também se o `postgres_exporter` entrar no cluster: aí `pg_stat_archiver_failed_count` e a idade do último segmento arquivado viram alerta.

Reversão: tirar `../../components/wal-archive` de `k8s/overlays/dev/kustomization.yaml` e aplicar. O `postgres-0` reinicia sem o arquivamento. O `kubectl apply -k` não remove o que saiu do overlay: apague o PVC `postgres-wal-archive` e o ConfigMap `postgres-wal-archive-<hash>` à mão, o que descarta o arquivo.
