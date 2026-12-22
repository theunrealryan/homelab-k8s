# 0019. Versão da tarefa e ETag forte

Status: Aceita

Data: 2026-12-21

## Contexto

O `PUT /tasks/<id>` sobrescrevia a tarefa sem saber se outro cliente a mudou desde a leitura: a última escrita vencia em silêncio. Também não havia como ler uma tarefa só, nem como saber se a cópia do cliente continuava válida. A regra de que uma migration nova só acrescenta ([API](../api.md)) nunca tinha sido exercida: só existia a 0001.

Durante o rollout, pods da versão anterior convivem com o schema novo ([ADR 0005](0005-migrations-em-initcontainer.md)). A versão anterior faz `INSERT INTO tasks (title)`, `SELECT id, title, done` com colunas nomeadas, `UPDATE` sem a coluna nova, e o `/ready` dela exige `max(version) >= 1` em `schema_migrations`. Todas as comparações são `>=`, então um schema à frente é aceito.

## Decisão

- Migration `0002_add_task_version.sql`: `ALTER TABLE tasks ADD COLUMN version BIGINT NOT NULL DEFAULT 1`. Um `DEFAULT` constante não reescreve a tabela no Postgres 18 ([ALTER TABLE](https://www.postgresql.org/docs/18/sql-altertable.html): o valor fica no catálogo e a operação é rápida mesmo em tabela grande). `BIGINT` evita o estouro de um contador que só cresce.
- A versão é o ETag. Ele é forte, no formato `"<versão>"`, e vai só no header: o corpo JSON das tarefas não muda.
- `GET /tasks/<id>` devolve a tarefa e o `ETag`. Com `If-None-Match` igual ao atual (ou `*`, ou um fraco, pela comparação fraca) responde 304 sem corpo e com o `ETag`.
- `PUT` faz `UPDATE ... SET version = version + 1 WHERE id = %s [AND version = ANY(%s)] RETURNING ...` e devolve o `ETag` novo. A comparação está no `WHERE`: não há leitura antes da escrita. Um segundo `UPDATE` que espera o lock da linha reavalia o `WHERE` com a linha já commitada e não casa mais.
- `If-Match` é opcional. Ausente, o `PUT` mantém o comportamento de antes. `*` vale se a tarefa existe. Uma lista vale se alguma versão forte for a atual. ETag fraco, mal formado ou de outra versão dá 412.
- `DELETE` também aceita `If-Match`, com a mesma regra: apagar uma tarefa que outro cliente acabou de editar é o mesmo conflito de uma escrita perdida.
- 404 e 412 se separam assim: quando o `UPDATE` ou o `DELETE` com versão não afeta linha, um `SELECT` só dessa falha diz se a tarefa existe (412) ou não (404). O `SELECT` não decide nada sobre a escrita, só classifica a falha. Sem `If-Match`, a falha é sempre 404.
- Um corpo inválido continua dando 400 antes de qualquer consulta, mesmo com `If-Match`.
- `Cache-Control: no-store` continua em todas as respostas, inclusive no 304.

### O que o `no-store` implica para o 304

O `no-store` proíbe cache de guardar a resposta. Um navegador ou proxy não tem cópia para revalidar e não manda `If-None-Match` por conta própria. O 304 serve a quem guarda o `ETag` e o corpo por conta própria, como um SDK ou um script, e poupa o corpo na rede. Para esses clientes o `no-store` não atrapalha, e a API não quer que intermediários guardem tarefas. O 304 leva o mesmo `Cache-Control` do 200.

### Papel da API

O `tasks_app` já tem `SELECT`, `INSERT`, `UPDATE` e `DELETE` na tabela inteira, que cobre colunas criadas depois, e `SELECT` em `schema_migrations` ([ADR 0018](0018-api-com-papel-so-dml.md)). O `app-role.sh` e o initdb não mudam. O `ALTER TABLE` roda no initContainer com o papel `tasks`, dono da tabela.

## Alternativas

- ETag calculado do conteúdo (hash de `title` e `done`): não precisa de coluna, mas dois `PUT` com o mesmo conteúdo devolvem o mesmo ETag, e a comparação teria de ler antes de escrever.
- `updated_at` como validador: a resolução do relógio pode juntar duas escritas no mesmo valor. Recusada.
- Trigger que incrementa a versão em todo `UPDATE`: fecharia a janela do rollout descrita abaixo, mas põe lógica de aplicação no banco e exige cuidado para não contar duas vezes com o `version + 1` do código. Recusada por ora.
- `If-Match` obrigatório no `PUT`: quebraria os clientes que existem. Fica opcional.
- ETag fraco: a semântica do `If-Match` exige comparação forte, e a versão muda a cada escrita.

## Consequências

- O `PUT` sem `If-Match` segue sobrescrevendo. A proteção só vale para quem manda o header.
- Janela do rollout: um pod da versão anterior que atende um `PUT` não incrementa a versão. Entre o início do rollout e a saída do último pod antigo, um cliente pode ler o ETag num pod novo, ter a tarefa editada por um pod antigo e ainda ver o `If-Match` passar. O teste `test_previous_release_write_does_not_bump_the_version` registra esse comportamento. Como nenhum cliente manda `If-Match` antes da primeira imagem com esta mudança, a janela só existe para quem adotar o header durante o rollout.
- Voltar para a imagem anterior depois da migration funciona: o `/ready` dela aceita o schema à frente, e a coluna fica sem uso. Reverter a migration é uma migration nova que remove a coluna, depois que nenhuma imagem a use.
- O `ALTER TABLE` pede `ACCESS EXCLUSIVE` por um instante, sob o `lock_timeout` de 10 s do runner.
- Medido num Postgres 18.7 descartável: com 1 milhão de linhas (57 MB), a 0002 levou 0,021 s, o `relfilenode` da tabela e o tamanho ficaram iguais e as 1 milhão de linhas passaram a ter `version = 1`.
- Medido no mesmo Postgres: a atualização de um schema com a 0001 e 3 linhas para a 0002 manteve as linhas e o `relfilenode`. O SQL da versão anterior (check, `INSERT`, `SELECT`, `UPDATE`, `DELETE`) rodou sem erro contra o schema novo, e o `/ready` com `expected_version = 1` respondeu 200.
- Com o papel `tasks_app` criado pelos mesmos `GRANT` do `app-role.sh`, a migration 0002 aplicada depois e a API conectada como `tasks_app`, `GET`, `PUT` com `If-Match`, `PUT` com versão velha (412), `POST` e `DELETE` funcionaram.
- Concorrência medida com duas conexões reais: um `UPDATE` parado no lock da linha e um `PUT` com a versão antiga terminaram em 412 depois do commit; 10 rodadas de dois `PUT` simultâneos com o mesmo ETag deram sempre um 200 e um 412; se o vencedor apaga a tarefa, o `PUT` que esperava dá 404.

## Gatilho de revisão

Revisar se um segundo cliente passar a escrever tarefas (aí o `If-Match` obrigatório entra em discussão com o código 428), ou se a janela do rollout incomodar na prática (aí o trigger volta à mesa).
