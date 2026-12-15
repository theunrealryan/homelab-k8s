# 0002. Postgres em StatefulSet, sem operador

Status: Aceita

Data: 2026-12-07

## Contexto

A versão Swarm guardava as tarefas em memória. A migração precisava de um banco persistente. As opções eram um `StatefulSet` com a imagem oficial do Postgres ou um operador (CloudNativePG, por exemplo), que traz réplicas, failover e backup.

## Decisão

Um `StatefulSet` de uma réplica por ambiente, imagem `postgres:18.7`, PVC do `local-path` montado em `/var/lib/postgresql`. A aplicação conecta com o papel `tasks`, sem superuser, criado pelo script `k8s/base/postgres-initdb.sh` na primeira inicialização. O superuser tem senha própria no mesmo Secret.

## Alternativas

- Operador (CloudNativePG, por exemplo), que traz réplicas, failover e backup: não adotado porque o `StatefulSet` de uma réplica atende o homelab. O operador passa a valer a pena quando houver necessidade de réplica, failover ou backup contínuo.

## Consequências

- Um único pod: reiniciar o Postgres deixa a API sem banco por alguns segundos. A readiness tira a API do balanceamento nesse intervalo, e o pool descarta conexões mortas com `check_connection`.
- O script de initdb só roda com o volume vazio. Trocar a senha depois exige `ALTER ROLE` no banco além de atualizar o Secret.
- Na imagem oficial, a partir do 18 o `PGDATA` inclui a versão (`/var/lib/postgresql/18/docker`). Uma imagem de major diferente inicializa um banco vazio em outro diretório; atualizar de major exige `pg_dump` e restore, ou `pg_upgrade`.
- O PV do `local-path` vive dentro do container do nó k3d. `k3d cluster delete` apaga os dados.
- A imagem oficial `postgres:18.7` fixada tinha 12 HIGH com correção no Debian (glibc, OpenSSL, zstd) em 15/12/2026, e a imagem da API recebe `apt upgrade` no build. O risco fica aceito até 15/01/2027. Se até lá não sair imagem oficial com as correções, a imagem do Postgres passa a ser construída neste repositório com `apt upgrade`, como a da API, e assinada pelo mesmo CI.
- Um operador passa a valer a pena quando houver necessidade de réplica, failover ou backup contínuo.

Reversão: trocar o `StatefulSet` do Postgres por um operador e levar os dados com `pg_dump` e restore, o mesmo caminho que esta ADR cita para atualizar de major.
