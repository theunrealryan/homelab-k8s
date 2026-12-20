# A API

[Voltar ao README](../README.md)

| Método | Rota | Resposta |
| --- | --- | --- |
| `GET` | `/tasks` | Lista de tarefas em ordem de id, 50 por página (`?limit=` de 1 a 100). Se houver mais, o header `Link` traz a próxima página (`</tasks?limit=50&after=50>; rel="next"`); `limit` ou `after` inválido dá 400 |
| `POST` | `/tasks` | Cria; corpo `{"title": "..."}` com 1 a 200 caracteres |
| `PUT` | `/tasks/<id>` | Atualiza `title` e/ou `done` (booleano) |
| `DELETE` | `/tasks/<id>` | Remove |
| `GET` | `/health` | *Liveness*: só confirma que o processo responde, sem tocar no banco |
| `GET` | `/ready` | *Readiness*: testa o Postgres e confere se o schema está na versão que o código espera |

As métricas Prometheus ficam em `:9100/metrics`, na porta `metrics` do mesmo Service. O Ingress só encaminha para a porta `http`, e a NetworkPolicy só deixa o Prometheus chegar na `metrics`. Corpos acima de 16 KiB recebem 413.

As rotas e o formato das respostas são os da versão Swarm; a validação de entrada ficou mais estrita (tamanho do título e `done` booleano).

O schema vem de migrations SQL numeradas em `app/tasks_api/migrations/`, aplicadas por um *initContainer* (`python -m tasks_api.migrate`) com a mesma imagem da API. Cada versão aplicada fica registrada em `schema_migrations`. O runner roda numa transação só, sob `pg_advisory_xact_lock` e com `lock_timeout` de 10 s: pods subindo juntos esperam o primeiro e não aplicam nada de novo, e uma migration que falha não deixa nada pela metade. Com o Postgres pronto, 5 de 69 inícios do init container em 7 dias receberam `Connection refused` na primeira conexão e passaram na execução seguinte, uns 2 s depois; por isso a conexão tenta de novo até 10 vezes, com 1 s de intervalo, e cada tentativa espera no máximo os 3 s do `PGCONNECT_TIMEOUT` do ConfigMap. Como o rollout mantém pods da versão anterior servindo, uma migration nova só acrescenta (coluna, tabela, índice) e nunca remove algo que a versão anterior ainda use. Por rodar dentro de uma transação, uma migration não pode usar `CREATE INDEX CONCURRENTLY` nem `VACUUM`. Migration já aplicada não se edita: a correção entra como arquivo novo.
