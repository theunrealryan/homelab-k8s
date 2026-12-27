# A API

[Voltar ao README](../README.md)

| Método | Rota | Resposta |
| --- | --- | --- |
| `GET` | `/tasks` | Lista de tarefas em ordem de id, 50 por página (`?limit=` de 1 a 100). Se houver mais, o header `Link` traz a próxima página (`</tasks?limit=50&after=50>; rel="next"`); `limit` ou `after` inválido dá 400 |
| `POST` | `/tasks` | Cria; corpo `{"title": "..."}` com 1 a 200 caracteres |
| `GET` | `/tasks/<id>` | Uma tarefa, com o header `ETag`; com `If-None-Match` igual ao atual, 304 sem corpo; 404 se não existe |
| `PUT` | `/tasks/<id>` | Atualiza `title` e/ou `done` (booleano) e devolve o `ETag` novo; aceita `If-Match` |
| `DELETE` | `/tasks/<id>` | Remove; aceita `If-Match` |
| `GET` | `/health` | Confirma que o processo responde, sem tocar no banco. A sonda de liveness usa a porta `metrics` ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)) |
| `GET` | `/ready` | *Readiness*: testa o Postgres e confere se o schema está na versão que o código espera |

As métricas Prometheus ficam em `:9100/metrics`, na porta `metrics` do mesmo Service. O Ingress só encaminha para a porta `http`, e a NetworkPolicy só deixa o Prometheus chegar na `metrics`. Num `POST` ou `PUT`, um corpo acima de 16 KiB recebe 413, com qualquer `Content-Type` e também em blocos (*chunked*): até 32 KiB quem responde é a API, com o erro em JSON; acima disso é o Traefik, com o texto `Request Entity Too Large` ([Entrada](seguranca.md#entrada)). Um JSON aninhado demais para o parser (16 mil `[` cabem nos 16 KiB) recebe 400 como qualquer corpo inválido. Um método fora dos aceitos pela rota recebe 405 com o header `Allow`.

Um 503 num `POST`, `PUT` ou `DELETE` não garante que nada foi gravado: se a conexão com o banco cai depois do `COMMIT` e antes da resposta dele, a API não sabe o resultado. Repetir o `POST` pode criar a tarefa duas vezes, e repetir um `PUT` com o mesmo `If-Match` pode dar 412 por causa da própria escrita. Antes de repetir, leia a tarefa ou a lista.

As quatro rotas da versão Swarm (`GET` e `POST /tasks`, `PUT` e `DELETE /tasks/<id>`) continuam, com o mesmo corpo nas respostas de sucesso. `GET /tasks/<id>`, `/health`, `/ready`, a paginação e o `ETag` não existiam lá. A validação de entrada ficou mais estrita (tamanho do título e `done` booleano).

O schema vem de migrations SQL numeradas em `app/tasks_api/migrations/`, aplicadas por um *initContainer* (`python -m tasks_api.migrate`) com a mesma imagem da API. Cada versão aplicada fica registrada em `schema_migrations`. O runner roda numa transação só, sob `pg_advisory_xact_lock` e com `lock_timeout` de 2 s: pods subindo juntos esperam o primeiro e não aplicam nada de novo, e uma migration que falha não deixa nada pela metade. Os 2 s ficam abaixo do `statement_timeout` de 5 s da API porque um `ALTER TABLE` à espera do lock segura todas as consultas que chegam depois dele. Com uma transação de leitura aberta na tabela, o limite anterior de 10 s fez 4 `GET /tasks` responderem 503; com 2 s, os 512 da mesma medição responderam 200, o mais lento em 2,0 s. Quem espera mais que isso falha, e o initContainer roda de novo. Com o Postgres pronto, 5 de 69 inícios do init container em 7 dias receberam `Connection refused` na primeira conexão e passaram na execução seguinte, uns 2 s depois; por isso a conexão tenta de novo até 10 vezes, com 1 s de intervalo, e cada tentativa espera no máximo os 3 s do `PGCONNECT_TIMEOUT` do ConfigMap. Como o rollout mantém pods da versão anterior servindo, uma migration nova só acrescenta (coluna, tabela, índice) e nunca remove algo que a versão anterior ainda use. A 0002 (coluna `version`, `NOT NULL DEFAULT 1`) é a primeira a seguir a regra: o `INSERT`, o `SELECT` com colunas nomeadas e o `/ready` da versão anterior (que aceita schema à frente) funcionam contra ela, e um `PUT` atendido por um pod antigo não incrementa a versão. Por rodar dentro de uma transação, uma migration não pode usar `CREATE INDEX CONCURRENTLY` nem `VACUUM`. Migration já aplicada não se edita: a correção entra como arquivo novo.

## Versão e ETag

Cada tarefa tem uma versão inteira, que começa em 1 e sobe de 1 a cada `PUT`. Ela aparece só no header `ETag`, forte, no formato `"<versão>"`; o corpo JSON não muda. Um `PUT` ou `DELETE` pode mandar `If-Match` para não sobrescrever uma mudança que o cliente não viu:

| `If-Match` | Resultado |
| --- | --- |
| ausente | escreve, como antes |
| `*` | escreve se a tarefa existe |
| `"3"` ou `"3", "4"` | escreve se a versão atual for uma das listadas |
| ETag fraco (`W/"3"`), mal formado ou de outra versão | 412, sem escrever |

Um elemento vazio na lista, como em `"3",`, é ignorado, no `If-Match` e no `If-None-Match`.

A tarefa que não existe dá 404, com ou sem `If-Match`, e um corpo inválido dá 400 antes de qualquer comparação. A comparação de versão está no `WHERE` do `UPDATE` e do `DELETE`, então dois `PUT` com o mesmo ETag dão um 200 e um 412, mesmo simultâneos. O `DELETE` aceita `If-Match` pelo mesmo motivo do `PUT` ([ADR 0019](adr/0019-versao-da-tarefa-e-etag-forte.md)).

O `Cache-Control: no-store` vale também no 304. Só o `GET` e o `HEAD` leem o `If-None-Match`; o `PUT` e o `DELETE` o ignoram. O header serve a clientes que guardam o ETag e a cópia por conta própria; navegadores e proxies não guardam nada e não revalidam.

## Contrato

[`app/openapi.yaml`](../app/openapi.yaml) (OpenAPI 3.0.3) descreve as rotas, os códigos de status, os headers (`Link`, `Allow`, `ETag`, `If-Match`, `If-None-Match`, `X-Content-Type-Options`, `Cache-Control`) e o corpo de cada erro. Foi escrito à mão e não é servido pela API nem entra na imagem.

`app/tests/test_contract.py` o confere de duas formas, no job `app` do CI, contra o Postgres real da fixture `pg_store`:

- O Schemathesis (`4.36.5`) monta a API em WSGI, sem rede, e gera requisições válidas e inválidas para cada operação. Cada resposta é validada contra a spec: status declarado, headers, corpo e `Allow` no 405. A semente é fixa e cada operação recebe 40 exemplos, o que leva cerca de 8 s. O 412 consta entre os status que o teste aceita para uma requisição válida, porque um `If-Match` que cumpre o schema pode citar uma versão velha.
- Dois testes comparam as rotas registradas no Flask com os caminhos e métodos da spec, nos dois sentidos. `HEAD`, `OPTIONS` e a rota `static` do Flask ficam de fora.

O fuzz não gera 16 mil níveis de aninhamento, então esse caso tem teste próprio em `test_api.py`. O limite de recursão varia com a plataforma e a versão do Python; o número vale para o Python 3.13 em Linux, o mesmo do CI e da imagem.

Com o código anterior à correção do `Allow`, o fuzz falhava em 4 testes com o erro `ST204` (405 sem `Allow`).

`app/requirements-dev.txt` é gerado do `.in` com `pip-compile --allow-unsafe --generate-hashes --output-file=requirements-dev.txt --strip-extras requirements-dev.in`, em Python 3.13. O Schemathesis e o PyYAML só entram nele, não no `requirements.txt` da imagem.
