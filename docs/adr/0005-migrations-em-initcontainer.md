# 0005. Migrations em initContainer

Status: Aceita

Data: 2026-12-08

## Contexto

O schema era criado pela própria API no boot, com `CREATE TABLE IF NOT EXISTS` e sem versão. Isso não permite alterar uma coluna com segurança. As migrations podiam rodar em dois lugares: num initContainer do Deployment ou num hook `Sync` do Argo CD. O hook só existe onde o Argo aplica, e o dev e o e2e do CI usam `kubectl apply`.

## Decisão

Migrations SQL numeradas em `app/tasks_api/migrations/`, aplicadas por um initContainer com a mesma imagem da API. O runner usa uma transação só, `pg_advisory_xact_lock` e `lock_timeout` de 2 s, abaixo do `statement_timeout` de 5 s da API. O `/ready` responde 503 enquanto o banco estiver numa versão abaixo da que a imagem espera.

## Alternativas

- Hook `Sync` do Argo CD: não adotado porque só existe onde o Argo aplica, e o dev e o e2e do CI usam `kubectl apply`.
- Schema criado pela própria API no boot, com `CREATE TABLE IF NOT EXISTS`: era o estado anterior e não permite alterar uma coluna com segurança, por não ter versão.

## Consequências

- O mesmo caminho roda no dev, no prod e no e2e, aplicado com `kubectl` no dev e no e2e e pelo Argo CD no prod.
- Todo pod novo executa o runner. Com 3 réplicas subindo juntas, uma aplicou a migration e as outras esperaram o lock e não aplicaram nada.
- O rollout mantém pods da versão anterior servindo, então uma migration só acrescenta. Remover uma coluna leva duas releases: primeiro o código para de usá-la, depois uma migration a remove.
- Por rodar numa transação, uma migration não pode usar `CREATE INDEX CONCURRENTLY` nem `VACUUM`.
- Se o Postgres estiver fora do ar quando um pod sobe, o runner tenta conectar 10 vezes, com 1 s entre as tentativas, antes de falhar. Se o Postgres continuar fora, o initContainer falha e o kubelet tenta de novo com backoff exponencial, de até 5 min entre tentativas.

Reversão: remover o initContainer `migrate` de `k8s/base/api-deployment.yaml` e rodar o runner num hook `Sync` do Argo CD, que só atende o prod.
