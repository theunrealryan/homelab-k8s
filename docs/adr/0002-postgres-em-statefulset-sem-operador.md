# 0002. Postgres em StatefulSet, sem operador

Status: Aceita. Risco da imagem encerrado pela [ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)

Data: 2026-12-07

> Atualizada depois (24/12/2026): desde a [ADR 0018](0018-api-com-papel-so-dml.md), a API conecta com o papel `tasks_app`, só com DML. O papel `tasks`, citado na Decisão, ficou para o init container `migrate`.

## Contexto

A versão Swarm guardava as tarefas em memória. A migração precisava de um banco persistente. As opções eram um `StatefulSet` com a imagem oficial do Postgres ou um operador (CloudNativePG, por exemplo), que traz réplicas, failover e backup.

## Decisão

Um `StatefulSet` de uma réplica por ambiente, imagem do Postgres 18.7 construída em `images/postgres` a partir da oficial, PVC do `local-path` montado em `/var/lib/postgresql`. A aplicação conecta com o papel `tasks`, sem superuser, criado pelo script `k8s/base/postgres-initdb.sh` na primeira inicialização. O superuser tem senha própria no mesmo Secret.

## Alternativas

- Operador (CloudNativePG, por exemplo), que traz réplicas, failover e backup: não adotado porque o `StatefulSet` de uma réplica atende o homelab. O operador passa a valer a pena quando o prod guardar dados que não podem perder até um dia, ou quando a volta não puder esperar alguém restaurar um dump.
- Levar ao prod o arquivamento de WAL do dev ([ADR 0020](0020-arquivamento-de-wal-e-pitr-no-dev.md)): não cobre a perda do nó, porque o arquivo fica num volume `local-path` do mesmo pod e se perde junto.

## Consequências

- Um único pod: reiniciar o Postgres deixa a API sem banco por alguns segundos. A readiness tira a API do balanceamento nesse intervalo, e o pool descarta conexões mortas com `check_connection`.
- O `/ready` consulta o banco porque todas as rotas de tarefas dependem dele: a consulta deixa fora do Service um pod que espera um schema mais novo que o do banco, e faz o pool tentar reconectar depois de uma queda. O preço é que uma falha do banco tira todas as réplicas do Service em uns 15 s, e daí em diante o 503 vem do Traefik, sem o corpo de erro da API.
- Sem banco, a API responde 503 em cerca de 1 s e volta a servir poucos segundos depois de o Postgres aceitar conexões. Quatro limites em `app/tasks_api/store.py` garantem isso: o pool espera 1 s por uma conexão (`timeout`), desiste de reconectar depois de 1 s (`reconnect_timeout`), cada tentativa de conexão dura no máximo 2 s (`connect_timeout`) e dados sem confirmação derrubam a conexão em 5 s (`tcp_user_timeout`, para o banco que some sem RST). Depois de desistir, o pool só tenta de novo quando chega outra requisição; com o pod fora do Service, quem chega é a sonda de readiness, a cada 5 s. O `connect_timeout` do `conninfo` prevalece sobre o `PGCONNECT_TIMEOUT=3` do ConfigMap, que continua valendo para o init container das migrations.
- A queda foi medida no e2e com `kubectl delete pod postgres-0` sob carga. Antes dos limites, em 22/12/2026, o `/ready` voltou a 200 em 7,2 s depois de o `postgres-0` ficar Ready e a latência chegou a 11,9 s antes do 503. Depois, em cinco rodadas, o `/ready` voltou em 1,4 a 3,5 s, a latência máxima foi de no máximo 4,1 s, nenhuma resposta foi 500 e a API não reiniciou ([Medições](../medicoes.md#falha-rápida-sem-banco)).
- O script de initdb só roda com o volume vazio. Trocar a senha depois exige `ALTER ROLE` no banco além de atualizar o Secret.
- Na imagem oficial, a partir do 18 o `PGDATA` inclui a versão (`/var/lib/postgresql/18/docker`). Uma imagem de major diferente inicializa um banco vazio em outro diretório; atualizar de major exige `pg_dump` e restore, ou `pg_upgrade`.
- Se o nó do Postgres morre, o prod fica fora até ele voltar. O StatefulSet não cria outro `postgres-0` enquanto o antigo existir, e o volume só existe naquele nó. No ensaio do CI, o tráfego voltou de 11 a 34 s depois de o nó voltar, sem perder escrita confirmada ([Perda de um nó](../medicoes.md#perda-de-um-nó)).
- Se o nó não volta, a saída é [restaurar o último dump em outro nó](../runbooks/backup.md#o-nó-não-volta). No ensaio, isso levou de 134 a 139 s a partir da queda, sem contar o tempo de alguém perceber e achar o dump, e perdeu o que foi gravado depois dele. Com um dump por dia, essa perda é aceita porque o prod só recebe tráfego de teste.
- O PV do `local-path` vive dentro do container do nó k3d. `k3d cluster delete` apaga os dados.
- A imagem oficial `postgres:18.7` fixada tinha 12 HIGH com correção no Debian (glibc, OpenSSL, zstd) em 15/12/2026 (14 em 20/12/2026, pela [ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)), e o risco foi aceito até 15/01/2027.
- Aceitação encerrada em 20/12/2026: a imagem passou a ser construída neste repositório, sem o `gosu` nem a chave `ssl-cert-snakeoil`, e atestada pelo CI ([ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)). O Trivy não acha HIGH nem CRITICAL com correção nela.

Reversão: trocar o `StatefulSet` do Postgres por um operador e levar os dados com `pg_dump` e restore, o mesmo caminho que esta ADR cita para atualizar de major.
