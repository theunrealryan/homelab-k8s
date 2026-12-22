# 0002. Postgres em StatefulSet, sem operador

Status: Aceita. Risco da imagem encerrado pela [ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)

Data: 2026-12-07

## Contexto

A versão Swarm guardava as tarefas em memória. A migração precisava de um banco persistente. As opções eram um `StatefulSet` com a imagem oficial do Postgres ou um operador (CloudNativePG, por exemplo), que traz réplicas, failover e backup.

## Decisão

Um `StatefulSet` de uma réplica por ambiente, imagem do Postgres 18.7 construída em `images/postgres` a partir da oficial, PVC do `local-path` montado em `/var/lib/postgresql`. A aplicação conecta com o papel `tasks`, sem superuser, criado pelo script `k8s/base/postgres-initdb.sh` na primeira inicialização. O superuser tem senha própria no mesmo Secret.

## Alternativas

- Operador (CloudNativePG, por exemplo), que traz réplicas, failover e backup: não adotado porque o `StatefulSet` de uma réplica atende o homelab. O operador passa a valer a pena quando houver necessidade de réplica, failover ou backup contínuo.

## Consequências

- Um único pod: reiniciar o Postgres deixa a API sem banco por alguns segundos. A readiness tira a API do balanceamento nesse intervalo, e o pool descarta conexões mortas com `check_connection`.
- A queda foi medida no e2e em 22/12/2026 com `kubectl delete pod postgres-0` sob carga: o `/ready` voltou a 200 em 7,2 a 14,8 s (quatro rodadas), nenhuma resposta foi 500, a API não reiniciou e as tarefas criadas antes continuaram lá. Durante a queda, a latência chegou a 12,8 s antes do 503 ([Medições](../medicoes.md#upgrade-e-queda-do-banco-no-e2e)).
- O script de initdb só roda com o volume vazio. Trocar a senha depois exige `ALTER ROLE` no banco além de atualizar o Secret.
- Na imagem oficial, a partir do 18 o `PGDATA` inclui a versão (`/var/lib/postgresql/18/docker`). Uma imagem de major diferente inicializa um banco vazio em outro diretório; atualizar de major exige `pg_dump` e restore, ou `pg_upgrade`.
- O PV do `local-path` vive dentro do container do nó k3d. `k3d cluster delete` apaga os dados.
- A imagem oficial `postgres:18.7` fixada tinha 12 HIGH com correção no Debian (glibc, OpenSSL, zstd) em 15/12/2026 (14 em 20/12/2026, pela [ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)), e o risco foi aceito até 15/01/2027.
- Aceitação encerrada em 20/12/2026: a imagem passou a ser construída neste repositório, sem o `gosu` nem a chave `ssl-cert-snakeoil`, e atestada pelo CI ([ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)). O Trivy não acha HIGH nem CRITICAL com correção nela.

Reversão: trocar o `StatefulSet` do Postgres por um operador e levar os dados com `pg_dump` e restore, o mesmo caminho que esta ADR cita para atualizar de major.
