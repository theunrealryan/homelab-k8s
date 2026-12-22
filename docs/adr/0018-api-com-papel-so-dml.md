# 0018. API com um papel do Postgres só com DML

Status: Aceita

Data: 2026-12-21

## Contexto

A API e o initContainer `migrate` conectavam com o mesmo papel, `tasks`, dono do banco `tasks` e das tabelas. Quem executasse código na API podia, por isso, rodar `DROP TABLE`, `ALTER TABLE` e `TRUNCATE`. Pelo código, a API só lê e escreve linhas: o DDL fica em `app/tasks_api/migrate.py`, que roda no initContainer ([ADR 0005](0005-migrations-em-initcontainer.md)), e a API só faz `SELECT` em `schema_migrations`.

## Decisão

A API conecta com o papel `tasks_app`. O container `api` ganha `PGUSER=tasks_app` e `PGPASSWORD` do Secret `postgres-api`, no `env`, que prevalece sobre o `PGUSER=tasks` que vem do ConfigMap pelo `envFrom`. O initContainer `migrate` não muda: segue com `tasks` e com o Secret `postgres`. Nada muda de dono e o `REASSIGN OWNED` não é usado.

O papel é criado por `scripts/app-role.sh`, em transação, com `psql` dentro do `postgres-0` e a senha lida do Secret por stdin, como no `backup-role.sh`. Ele cria o papel se faltar, aplica a senha, e concede `CONNECT` no banco, `USAGE` no schema `public`, `SELECT`, `INSERT`, `UPDATE` e `DELETE` nas tabelas, `USAGE` e `SELECT` nas sequências, e retira o `INSERT`, o `UPDATE` e o `DELETE` do `schema_migrations`. `ALTER DEFAULT PRIVILEGES FOR ROLE tasks` repete os `GRANT` nas tabelas e sequências que o `migrate` criar depois. A senha vem do Terraform por campo write-only, em `postgres_api_password_revisions`, no Secret `postgres-api` ([ADR 0007](0007-senhas-do-postgres-pelo-terraform-write-only.md)).

O papel não vem do initdb, que só roda em volume vazio. Num ambiente novo, a ordem é: rollout do StatefulSet, `app-role.sh` e rollout do Deployment. O `bootstrap.sh`, o job `e2e` do CI e o `cluster/kubeadm/up.sh` seguem essa ordem; no sync do prod do `bootstrap.sh`, o `app-role.sh` roda enquanto o Argo espera. Num ambiente que já existe, a ordem é `terraform apply` (cria o Secret `postgres-api`), `app-role.sh <NS>` e só então o apply do overlay ou o sync do Argo. O `app-role.sh` não afeta a API antiga. Sem o Secret, o pod novo fica em `CreateContainerConfigError`, e sem o papel o `/ready` dele responde 503; o `maxUnavailable: 0` mantém os pods antigos nos dois casos.

O `restore.sh` aplica o dump com `--no-acl` e roda o `app-role.sh` ao fim. Um dump tirado depois desta mudança carrega `GRANT ... TO tasks_app` (6 linhas `GRANT` e `ALTER DEFAULT PRIVILEGES` no dump do dev), e o restore abortaria num volume novo, onde o papel ainda não existe. O `pg_restore --clean` também recria as tabelas sem os `GRANT` do dump antigo.

## Alternativas

- Papel `tasks_migrate` dono das tabelas, com `tasks` rebaixado a DML: separa os papéis, mas exige `REASSIGN OWNED` e mudar o dono do banco e das tabelas do prod. Recusada: o ganho de segurança é o mesmo e o risco é maior.
- Manter um papel só: sem custo, e a API continua com DDL.

## Consequências

- Um Secret e um papel a mais por ambiente, e um passo a mais na ordem de subida. Se o papel não existe, o `/ready` responde 503 até o `app-role.sh` rodar.
- Quem tem o superusuário ou o Secret `postgres` continua com DDL. O ganho é contra código executado na API, não contra o acesso ao Secret `postgres`.
- Uma tabela criada fora do `tasks` (por exemplo um `pg_restore` como `postgres`) não herda os `GRANT`; o `app-role.sh` os repõe.
- Medido no `tasks-dev` com a API na imagem promovida, depois do `app-role.sh` e do `kubectl apply -k` do overlay:
  - o `pg_stat_activity` mostrou 2 conexões do banco `tasks` com `tasks_app` e nenhuma com `tasks` (a API tem 1 réplica no dev); o `pg_stat_ssl` mostrou as 2 sem SSL;
  - `SET ROLE tasks_app; CREATE TABLE x();` falhou com `permission denied for schema public`, e `DROP TABLE tasks;` e `ALTER TABLE tasks ADD COLUMN z int;` com `must be owner of table tasks`;
  - `has_table_privilege` para `tasks_app` em `tasks`: `SELECT`, `INSERT`, `UPDATE` e `DELETE` retornaram `t`, e `TRUNCATE` retornou `f`; em `schema_migrations`, `SELECT` retornou `t` e `INSERT` retornou `f`; o papel não é superuser, não cria banco nem papel;
  - uma tabela criada como `tasks` dentro de uma transação desfeita já nasceu com `DELETE` e `USAGE` na sequência para `tasks_app`;
  - o `smoke.sh` passou em HTTPS, o log do `migrate` mostrou `schema up to date` e a contagem de `tasks` ficou em 6, a mesma de antes;
  - um Job criado a partir do CronJob de backup terminou `Complete`, com o restore verificado (`tasks=6 source=6`).
- Restore no dev de um dump tirado antes da mudança, com o `restore.sh` ainda sem `--no-acl`: 19 s, 6 tarefas antes e depois, `has_table_privilege('tasks_app','tasks','DELETE')` em `t`, a API ainda como `tasks_app` e o smoke verde.
- Restore no dev de um dump tirado depois da mudança, com `--no-acl`: 6 tarefas, `DELETE` em `t` para `tasks_app` e smoke verde.
- No `tasks-prod`, em 21/12/2026, a ordem foi: `backup.sh` e um Job do CronJob com restore verificado (`tasks=0 source=0`; o prod não tinha tarefas, então a contagem não diferencia nada), `app-role.sh`, `slo-gate.sh` e `prod-preflight.sh` com saída 0, dry-run do sync no SHA do merge (`Succeeded`) e sync no mesmo SHA. A sonda de `/ready` por HTTPS na 8443, com `curl -m 2` e `sleep 0.5`, de antes do sync até o Deployment sair do rollout (82 s), recebeu 129 respostas 200 e 0 falhas. O Argo terminou `Synced` e `Healthy`.
- Medido no `tasks-prod` depois do sync: o `pg_stat_activity` mostrou 4 conexões do banco `tasks`, todas de `tasks_app` e sem SSL (2 réplicas); `CREATE TABLE` negado com `permission denied for schema public`, `DROP TABLE tasks` e `ALTER TABLE` com `must be owner of table tasks`; `DELETE` em `t` e `TRUNCATE` em `f`; `INSERT` em `schema_migrations` em `f`; dono das tabelas ainda `tasks`; `PGUSER=tasks_app` no container `api`; log do `migrate` com `schema up to date`; smoke verde; um Job do CronJob de backup depois do sync terminou `Complete` com restore verificado.
- O `bootstrap.sh` e o `e2e` do CI passaram no CI do PR com a nova ordem.
- O `up.sh` rodou inteiro em 21/12/2026, no cluster kubeadm em VMs: saída 0 em 627 s, `app-role.sh` concluído na primeira chamada, API só como `tasks_app` e DDL negado. Os números e as consultas estão na [ADR 0015](0015-cluster-kubeadm-em-vms.md#medição-de-21122026-com-o-papel-tasks_app).
- Restore num volume novo, no job `from-scratch` do run 50919918082 (commit `a9cfc66`): o `bootstrap.sh` apagou o PVC `data-postgres-0` do dev, subiu o Postgres vazio e leu `papéis tasks_app em pg_roles antes do restore: 0`. O `restore.sh` repôs o papel pelo `app-role.sh`, o `backup-role.sh` repôs o `backup` e um segundo Job do CronJob terminou `Complete` com `tasks=3 source=3`. A contagem de tarefas foi 3 antes e 3 depois, o `pg_stat_activity` mostrou 1 conexão de `tasks_app` e nenhuma de `tasks`, e o smoke passou. O script levou 292 s no total.
- O e2e do CI cria uma tabela como `tasks` numa transação desfeita e confere com `has_table_privilege` que `tasks_app` tem `SELECT`, `INSERT`, `UPDATE` e `DELETE` nela (e `USAGE` na sequência). No run 50919918499 o teste passou para `tasks` e falhou, com `SELECT=f`, `INSERT=f`, `UPDATE=f`, `DELETE=f` e `SEQUENCE=f`, para uma tabela criada por `postgres`, que não tem o `ALTER DEFAULT PRIVILEGES`.
- A rotação da senha do `tasks_app` (`terraform apply`, `app-role.sh`, `rollout restart`) roda no `from-scratch` pelo `tests/rotation/run.sh`, no `tasks-dev`: senha nova conectando, antiga recusada, nenhuma gravação confirmada perdida, 0 falhas em `/ready` e de 3,4 s a 5,2 s sem 200 quando as sessões do pod antigo são derrubadas depois do `app-role.sh`. A ordem e as medidas estão no [runbook da API](../runbooks/tasks-api.md#rotação-da-senha-do-tasks_app).

## Gatilho de revisão

Revisar se a API passar a precisar de DDL (por exemplo, criar partições) ou se uma segunda aplicação usar o mesmo banco. Reversão: tirar `PGUSER` e o `PGPASSWORD` do `postgres-api` do container `api` e sincronizar; o papel `tasks_app` pode ficar, sem uso. Voltar a um commit anterior ao Secret `postgres-api` pede a ordem inversa da subida: primeiro sincronizar o Argo, para os pods deixarem de referenciar o Secret, e só depois aplicar o Terraform, que o remove. Aplicando o Terraform antes, o Secret some enquanto o Deployment ainda o usa e os pods novos ficam em `CreateContainerConfigError`.
