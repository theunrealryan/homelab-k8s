# 0007. Senhas do Postgres geradas pelo Terraform em campo write-only

Status: Aceita

Data: 2026-12-13

> Atualizada depois (21/12/2026): o Terraform passou a gravar também o Secret `postgres-api`, com a senha do papel `tasks_app` que a API usa, por campo write-only como o `postgres` ([ADR 0018](0018-api-com-papel-so-dml.md)). O e2e do CI e o `up.sh` criam os dois com `kubectl create secret`.

> Atualizada depois (24/12/2026): o restart da API citado na tabela do Contexto e nas Consequências ("só a API reinicia") vale só até a ADR 0018. Desde ela, a rotação de `tasks` e `postgres` não reinicia a API, e só a de `tasks_app` pede o restart.

## Contexto

As senhas do Postgres vinham de um `postgres.env` local, fora do Git, que o `secretGenerator` do Kustomize transformava no Secret `postgres-<hash>`. O arquivo existia só na máquina de quem aplicava, e um cluster novo dependia de alguém gerá-lo antes do primeiro apply. O repositório é público, então uma senha cifrada no Git deixaria o ciphertext no histórico para sempre. A senha do Grafana já era gerada pelo Terraform com `ephemeral "random_password"` e gravada num Secret pelo campo `data_wo`.

| | Sealed Secrets | SOPS + age | Terraform write-only |
| --- | --- | --- | --- |
| Onde a senha fica | Cifrada no Git; a chave privada fica no controller do cluster | Cifrada no Git; a chave age fica com quem aplica | Só no Secret do cluster, fora do Git e do state |
| Componente novo | Controller no cluster e a CLI `kubeseal` | CLI `sops` e um plugin no Kustomize ou no Argo CD | Nenhum: Terraform e provider `kubernetes` já estavam no projeto |
| Chave para guardar | A do controller; sem ela os SealedSecrets não abrem | A chave age; sem ela os arquivos não abrem | Nenhuma |
| Rotação | Gerar, cifrar, commit e PR | Gerar, cifrar, commit e PR | Subir a revisão no Terraform, apply, `ALTER ROLE` e restart da API |
| Cluster recriado | Restaurar a chave do controller antes do apply | Ter a chave age | Senhas novas; o initdb do volume novo cria os papéis com elas e o dump do `backup.sh` não carrega senhas |
| GitOps | O SealedSecret sincroniza como qualquer manifesto | Exige plugin de decriptação | O Secret fica fora do que o Git descreve |

## Decisão

Terraform com `ephemeral "random_password"` para as senhas dos papéis `tasks` e `postgres`, gravadas no Secret de nome fixo `postgres` de cada namespace (`tasks-dev` e `tasks-prod`) pelo campo `data_wo`, com `data_wo_revision` por ambiente em `postgres_password_revisions`. O Terraform grava só o Secret. Os namespaces, com os labels de Pod Security, continuam no Kustomize e são aplicados antes do Terraform num cluster novo.

## Consequências

- O `kubectl apply -k` não remove o que saiu do overlay, então os Secrets `postgres-<hash>` ficaram no cluster e a remoção é manual.
- A troca de `postgres-<hash>` para `postgres` mudou o spec do StatefulSet e do Deployment e reiniciou Postgres e API. No dev, o `ALTER ROLE` dos dois papéis rodou antes do apply, com o valor lido do Secret novo por stdin. Depois do rollout o smoke passou, as senhas novas entraram e as antigas foram recusadas.
- No prod, com backup antes, o mesmo procedimento rodou em sequência. Um `GET /ready` pelo Ingress a cada 200 ms ficou 27 s seguidos sem resposta 200 (39 respostas 503 e 6 timeouts de 2 s), começando 4 s depois do `ALTER ROLE`. O rollout de Postgres e API terminou 34 s depois do `ALTER ROLE`. Nas rotações seguintes o Secret não muda de nome e só a API reinicia.
- O `pg_hba.conf` da imagem oficial aceita conexões por socket local e por `127.0.0.1` sem senha. Um teste de senha só vale conectando pelo IP do pod, que cai na regra `scram-sha-256`.
- Sem hash no nome do Secret, a API não reinicia quando a senha muda. Desde a [ADR 0018](0018-api-com-papel-so-dml.md) a API conecta como `tasks_app`, então o `ALTER ROLE tasks` não derruba as conexões dela e a rotação de `tasks` não pede restart. Só o initContainer `migrate` usa a senha de `tasks`: um pod criado entre o `terraform apply` e o `ALTER ROLE` falha no `migrate` e tenta de novo até o `ALTER ROLE` rodar.
- O e2e do CI cria o Secret `postgres` com `kubectl create secret` e `openssl rand`.

Reversão: voltar ao `secretGenerator` do Kustomize com `postgres.env`, ou adotar Sealed Secrets ou SOPS conforme a tabela acima, e retirar o Secret `postgres` do Terraform em `infra/terraform/app-secrets.tf`.
