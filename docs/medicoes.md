# Medições e histórico

[Voltar ao README](../README.md)

## Conclusões

| Conclusão | Condição em que vale | O que não prova | Seção |
| --- | --- | --- | --- |
| Os containers do k3d usam cerca de 5,2 GiB com todo o ambiente no ar | Cluster ocioso em 20/12, dev e prod (2 réplicas da API), Docker Desktop com 8 vCPUs e 16 GB | O consumo sob carga; a memória da VM do WSL2 fica fora da conta | [Consumo medido](#consumo-medido) |
| Com `preStop` de 10 s e keep-alive maior no gunicorn, o rollout não teve resposta fora de 2xx; sem `preStop`, foram 989 | `GET /tasks` a 50 req/s no dev, 1 réplica, 11.252 requisições em 3 rodadas por configuração | O mesmo com escrita ou por HTTPS: as rodadas são de HTTP, antes do TLS. Também não separa o `preStop` do keep-alive, que mudaram juntos; o [controle do `e2e`](#upgrade-e-queda-do-banco-no-e2e) tirou só o `preStop` e teve 37 falhas | [Rollout sob carga](#rollout-sob-carga) |
| A troca de imagem que aplica a migration 0002 passou sob carga sem resposta fora de 2xx | Uma rodada no `e2e` (run 50947777064): dev com 1 réplica, `maxSurge: 1`, `maxUnavailable: 0` e `preStop` | Que outra migration seja compatível com o pod antigo, que atende enquanto ela roda | [Upgrade e queda do banco](#upgrade-e-queda-do-banco-no-e2e) |
| Apagado o `postgres-0`, o `/ready` volta a 200 de 1,4 a 3,5 s depois de ele ficar Ready, sem resposta 500 nem reinício da API | Dev no `e2e`, 5 iterações por segundo | Queda longa ou com mais carga. Os 503 subiram de 8 para 30 ou 31, porque agora falham em cerca de 1 s | [Falha rápida sem banco](#falha-rápida-sem-banco) |
| Com um nó morto, o prod para por 80 a 107 s se o nó tinha o Traefik (eram 6 min com a tolerância padrão), falha em 6% a 8% das requisições por cerca de 50 s se tinha uma das 2 réplicas da API (era metade antes do retry), e só volta com o nó se tinha o Postgres | k3d no CI, um agente morto por vez com `docker kill`, 10 req/s, K3s 1.35.12 e Traefik 3.8.1, 4 rodadas antes; depois, 3 com a mudança do Traefik e 3 com o retry somado, mais 1 no K3s 1.35.5 com o Traefik 3.6.13 | A queda do nó do control plane, a perda de energia e a queda de vários papéis juntos, que o ensaio separa antes de cada caso | [Perda de um nó](#perda-de-um-nó) |
| A 300 req/s, com o HPA começando em 2 réplicas, o p99 passou de 300 ms em 3 de 5 rodadas em 14/12 e em 1 de 5 em 20/12 | Prod no k3d do notebook, k6 no mesmo host, 180 s de carga | A capacidade em outro hardware; a diferença entre os dois dias não foi isolada | [HPA sob carga](#hpa-sob-carga) |
| Com 4 réplicas prontas desde o início, o p99 passou de 300 ms em 1 de 5 rodadas, e a mediana do p99 caiu de 351 ms para 234 ms | Comparado só com a série que começa em 2 réplicas no mesmo período, 14/12 e 15/12 | Que a diferença se repita: são cinco rodadas por série, e as faixas se sobrepõem | [4 réplicas desde o início](#cinco-rodadas-com-4-réplicas-desde-o-início) |
| Com a liveness em `GET /metrics`, o pod saturado não reiniciou; com `GET /health`, reiniciou nas 3 rodadas | Dev, 1 réplica com limite de 1 CPU, 300 req/s por 300 s via `port-forward` | Que as falhas diminuam (com `/metrics`, de 14.430 a 39.070 entre rodadas) ou que a sonda perceba todas as threads presas | [Liveness na porta de métricas](#liveness-na-porta-de-métricas-em-2112) |

## Consumo medido

Medido em 20/12/2026 (21:00 UTC) com todos os add-ons, dev e prod rodando, cluster ocioso, no Docker Desktop (WSL2), num notebook com Intel i5-11320H e 32 GB de RAM. O Docker Desktop recebe 8 vCPUs e 16 GB de memória: os 16 GB são o que o Docker recebe, não a RAM do notebook. O prod estava com 2 réplicas da API. Não inclui a memória da própria VM do WSL2.

`docker stats --no-stream`, por container do k3d (cerca de 5,2 GiB no total):

| Container k3d | Memória |
| --- | --- |
| server-0 (control plane) | 2,88 GiB |
| agent-0 | 1,15 GiB |
| agent-1 | 1,18 GiB |
| load balancer | 26 MiB |

`kubectl top pods -A`, soma dos pods por namespace (2.761 MiB no total, segunda leitura 40 s depois da primeira):

| Namespace | Memória | Maiores |
| --- | --- | --- |
| monitoring | 1.703 MiB | Prometheus 727, Grafana 626, Alloy 113, Loki 104 |
| argocd | 277 MiB | application-controller 147, repo-server 62, server 58 |
| cosign-system | 204 MiB | 2 réplicas do webhook, ~102 cada |
| kube-system | 179 MiB | Traefik 80, metrics-server 40, CoreDNS 37 |
| tasks-prod | 135 MiB | 2 réplicas da API (51 cada) e Postgres (33) |
| cert-manager | 121 MiB | cainjector 54 |
| tasks-dev | 88 MiB | API (53) e Postgres (35) |
| node-exporter | 54 MiB | 3 pods do DaemonSet, de 17 a 19 cada |

A diferença entre os containers e os pods é do próprio K3s (API server, etcd/kine, kubelet) e do cache de páginas. Os pods do Argo CD somaram cerca de 200 MiB logo depois de subir, em 14/12; em 20/12, ociosos, somavam 277 MiB. O chart não define limite de memória para nenhum deles.

A medição por container contra requests e limites, numa janela de 72 horas, está em [Capacidade](capacidade.md).

## Rollout sob carga

k6 rodando nativo no host (fora do Docker), 50 req/s constantes em `GET /tasks` por 75 s, com um `kubectl rollout restart` no meio de cada rodada, 1 réplica no dev. O script dessas rodadas saiu do repositório: hoje o `tests/resilience/rollout.sh` troca a imagem sob carga em todo e2e e falha com qualquer resposta fora de 2xx ([Upgrade e queda do banco no e2e](#upgrade-e-queda-do-banco-no-e2e)).

| Configuração da API | Rodadas | Requisições | Respostas fora de 2xx |
| --- | --- | --- | --- |
| Sem `preStop` | 3 | 11.252 | 989 (53, 458 e 478) |
| `preStop` de 10 s, `terminationGracePeriodSeconds: 40` e `--keep-alive 95` no gunicorn | 3 | 11.252 | 0 |

O k6 não descartou nenhuma iteração em nenhuma rodada. As rodadas foram registradas em 07/12/2026, e a saída bruta do k6 não está no repositório. O SHA da imagem não ficou no histórico: a configuração sem `preStop` é a anterior ao commit `963cd8c` e a com `preStop` é a posterior.

O total de 11.252 é o mesmo nas duas configurações e fica 2 acima de 3 × 50 × 75 = 11.250. O executor `constant-arrival-rate` conta `taxa × duração + 1`: três rodadas de 75 s contra o dev, sem restart, deram 3.751 cada em 20/12, ou 11.253 no total, uma a mais que as 11.252 de 07/12. Sem a saída bruta de 07/12, não há como saber qual rodada teve 3.750.

As rodadas desta seção e as de [HPA sob carga](#hpa-sob-carga) foram por HTTP na porta 8080, antes do TLS. Hoje o `loadtest/hpa.js` vai por padrão para `https://<host>:8443`, com o host apontado para `127.0.0.1` pelo próprio k6 e sem verificar o certificado da CA local; `BASE` e `HOST` mudam o destino. Conferido com 10 s no prod: 3.301 requisições, nenhuma fora de 2xx.

## Upgrade e queda do banco no e2e

`tests/resilience/` roda no job `e2e` do CI, depois do smoke, contra o dev com 1 réplica. O k6 (`traffic.js`) faz 20 iterações por segundo de `POST`, `GET`, `PUT` e `DELETE` em `/tasks` pelo Traefik. Conta como falha qualquer resposta fora de 2xx, qualquer timeout e qualquer iteração descartada; na queda do banco, o 503 e a iteração descartada deixam de contar.

Upgrade (`rollout.sh`): o dev sobe com o digest do overlay (`sha256:3a5c538d...`, o mesmo do prod), o k6 liga, e aos 10 s o script troca a imagem pela do build com `kubectl apply -k`. O rollout usa `maxSurge: 1` e `maxUnavailable: 0`, o dev não tem PDB e o pod a mais coube na quota. Em todas as rodadas com `preStop` o rollout terminou 4 a 5 s depois do `apply` e o pod antigo saiu aos 28 ou 29 s, depois do `preStop` de 10 s. Na run 50947777064 a imagem promovida (`sha-19cccf4`) tinha só a migration 0001 e o build tem a 0002, que o `initContainer` do pod novo aplica enquanto o antigo atende. Na run 50948645207 o overlay já apontava para uma imagem com a 0002 (`sha-dbd5712`) e o `initContainer` registrou `schema up to date`.

| Run | Configuração | Requisições | Fora de 2xx |
| --- | --- | --- | --- |
| 50944992599 | Com `preStop`, carga de 90 s | 7.204 | 0 |
| 50946259560 | Com `preStop`, carga de 50 s | 4.004 | 0 |
| 50947777064 | Com `preStop`, carga de 50 s, promovida sem a migration 0002 e build com ela | 4.004 | 0 |
| 50948645207 | Com `preStop`, carga de 50 s, promovida e build com a 0002 | 4.004 | 0 |
| 50947089309 | Sem `preStop` (controle negativo) | 3.976 | 37: 11 respostas 502 e 26 timeouts de 5 s |

No controle, o passo do upgrade ficou vermelho (`failed_requests` em 37 e 7 iterações descartadas) e o da queda do banco nem rodou.

A carga do upgrade não tem duração fixa: o k6 sobe com teto de 120 s e o script o encerra pela REST API (`PATCH /v1/status` com `stopped: true`) 5 s depois de o pod antigo sair. Um k6 parado assim sai com código 103 com ou sem limite reprovado (testado com o mesmo script, uma rodada sem falha e outra com uma), então o veredito vem do `handleSummary` de `rollout-traffic.js`, que grava os limites reprovados num JSON. A carga era de 50 s fixos até a run 50952466725, que falhou porque o pod antigo saiu aos 46 s, contra 27 a 29 s nas outras, com 0 falhas no k6 e a runner lenta (p95 de 35 ms, contra 3 a 4 ms). Os eventos do pod antigo mostram duas falhas de readiness, 26 e 30 s depois do `Killing`, o que bate com o `preStop` de 10 s mais o `--graceful-timeout 20` do gunicorn: o worker não saiu com o SIGTERM e o master o encerrou no limite. É uma inferência, porque o log desse pod não foi guardado; o script agora imprime o log do pod antigo sem as linhas de acesso.

| Run | Caso | Resultado |
| --- | --- | --- |
| 50955835834 | Normal | Verde: pod antigo fora aos 27 s, carga encerrada aos 33 s |
| 50955844458 | `preStop` de 30 s, script antigo | Vermelho: pod antigo fora aos 48 s e "a carga de 50s acabou antes do fim do rollout" |
| 50955849953 | `preStop` de 30 s, script novo | Verde: pod antigo fora aos 47 s, carga encerrada aos 54 s, 4.312 requisições, 0 falhas |
| 50955854484 | Sem `preStop`, script novo | Vermelho: 36 falhas em 1.770 requisições (11 respostas 502 e 25 timeouts) e 6 iterações descartadas |

Queda do banco (`postgres-outage.sh`), com a API antes de reduzir as esperas do pool: com 5 iterações por segundo, o script cria 5 tarefas, apaga o pod `postgres-0` e consulta o `/ready` a cada 0,5 s. Exige que o `/ready` saia de 200 (senão a queda não foi observada), que volte a 200 em 3 consultas seguidas em até 25 s, que nenhuma resposta seja diferente de 2xx e 503, que o nome, o UID e o `restartCount` dos pods da API não mudem, que o UID do `postgres-0` mude e que as 5 tarefas continuem com o mesmo título.

| Run | `/ready` fora de 200 | `/ready` de volta a 200 | 503 | Outras fora de 2xx | Latência p95 / máxima |
| --- | --- | --- | --- | --- | --- |
| 50944992599 | 2 s depois | 7,2 s | 0 (30 timeouts de 5 s) | 0 | não medida |
| 50946259560 | 2 s depois | 14,8 s | 8 de 488 | 0 | 7,65 s / 12,83 s |
| 50947777064 | 2 s depois | 14,2 s | 8 de 488 | 0 | 7,32 s / 12,62 s |
| 50948645207 | 2 s depois | 13,8 s | 8 de 496 | 0 | 6,62 s / 11,93 s |
| 50949464424 | 2 s depois | 6,9 s | 3 de 571 | 0 | 127 ms / 6,04 s |

Os tempos contam a partir do `kubectl delete pod`; a recuperação variou de 6,9 a 14,8 s em cinco rodadas. O limite de 25 s fica acima do pior tempo medido (14,8 s) e abaixo dos 30 s de `terminationGracePeriodSeconds`: se o Postgres for morto por não parar a tempo, o teste reprova a recuperação. Com o limite anterior, de 45 s, isso apareceu só como latência alta no run 51664188677 (38,5 s de queda, 7,86 s no pior pedido). Na primeira rodada o timeout do cliente era de 5 s e 30 de 4.498 requisições estouraram sem resposta; nas outras o timeout é de 15 s e todas as requisições tiveram resposta. Nessas rodadas a API devolvia o 503 só depois de o pool esperar até 5 s por uma conexão, e com 4 threads do gunicorn presas nessa espera as requisições seguintes ficavam na fila, por isso a latência chegava a 12 s. A seção [Falha rápida sem banco](#falha-rápida-sem-banco) mostra o resultado depois de reduzir essas esperas. Nenhuma resposta foi 500 em nenhuma rodada.

O acréscimo no job `e2e` foi de 81 s: 3 min 17 s na run 50947777064 contra 1 min 56 s na `main` (run 50945931456), com 52 s do upgrade e 31 s da queda. Os dois testes não olham o caminho nem o valor das probes: usam o `/ready` pelo Traefik e o `restartCount` dos pods.

## Falha rápida sem banco

Quatro parâmetros em `app/tasks_api/store.py` limitam quanto uma thread espera pelo Postgres: `timeout=1` e `reconnect_timeout=1` no `ConnectionPool` (antes 5 s e o padrão de 300 s), `connect_timeout=2` e `tcp_user_timeout=5000` na conexão (antes ausentes). Pela documentação do `psycopg_pool` 3.3.4 e pelo código dele, depois de `reconnect_timeout` o pool chama `reconnect_failed()`, que por padrão não faz nada, e só tenta de novo quando chega outra requisição (ou `pool.check()`); com o padrão de 300 s as tentativas seguiam o backoff de 1, 3, 7 e 15 s depois da primeira falha. Na libpq, o `connect_timeout` dado na conexão prevalece sobre o `PGCONNECT_TIMEOUT` do ambiente, e o `tcp_user_timeout` é em milissegundos.

Testes do `pytest` (`app/tests/test_database_outage.py` e `test_network_partition.py`), no job `app`. O primeiro põe um proxy TCP na frente do Postgres da fixture, fecha por 8 s e reabre. O segundo sobe um Postgres num container, conecta pelo IP dele e roda `docker network disconnect`, o que some com o par sem RST.

| Medida | Antes | Depois |
| --- | --- | --- |
| `GET /tasks` com o banco fora até o 503 | 5,01 e 5,04 s (run 50954895790) | 1,03 s em 3 execuções locais em container Linux; o teste exige menos de 2 s e passa no CI |
| `check()` volta a `True` depois de o banco voltar | 6,49 s (run 50954895790); 5,9 a 7,7 s em 4 execuções locais em container Linux | menos de 3 s, limite do teste, que passa no CI |
| Chamada numa conexão cujo par sumiu sem RST | presa depois dos 8 s do limite do teste, nas duas execuções da run 50954895790 | 5,06 s (run 50957342006) |
| Conexão a um destino mudo com `PGCONNECT_TIMEOUT=30` | 30,0 s | 2,0 s |

Com a API antiga, o teste de volta a `True` passou numa das duas execuções da run 50954895790 e falhou na outra e nas quatro locais, porque o resultado depende do momento em que cai a tentativa do backoff. Os outros três falharam nas duas execuções. Os testes somam cerca de 20 s ao passo do `pytest` do job `app` (14 s na `main`, 33 s com eles).

E2e (`postgres-outage.sh`, 5 iterações por segundo, `kubectl delete pod postgres-0`). O script passou a registrar o instante em que o novo `postgres-0` fica Ready, lido por polling a cada 0,2 s (a precisão é de cerca de 0,4 s), a exigir o `/ready` em 200 até 6 s depois dele e a falhar o k6 com latência máxima de 5 s ou mais. A carga agora só para depois da recuperação mais 5 s, por isso a última coluna tem duração diferente.

| Run | API | `/ready` em 200 depois do `postgres-0` Ready | `/ready` em 200 depois de apagar o pod | 503 | Latência p95 / máxima | 500 e reinícios |
| --- | --- | --- | --- | --- | --- | --- |
| 50955713675 | antes | 7,18 s (acima do limite de 6 s) | 13,83 s | 8 de 496 | 6,61 s / 11,92 s | 0 e 0 |
| 50956451900 | depois | 3,13 s | 10,17 s | 30 de 510 | 2,17 s / 4,08 s | 0 e 0 |
| 50957342006 | depois | 3,52 s | 10,13 s | 30 de 510 | 2,16 s / 4,07 s | 0 e 0 |
| 50958083052 | depois | 3,24 s | 9,47 s | 30 de 330 | 2,70 s / 4,09 s | 0 e 0 |
| 50958946129 (duas execuções) | depois | 1,45 s e 3,41 s | 10,19 s e 10,90 s | 30 de 334 e 31 de 331 | 2,72 s / 3,93 s e 2,78 s / 4,04 s | 0 e 0 |

A linha de antes é do script novo contra a API antiga, num PR descartado. O `loadtest/ci.js` em todas as runs de depois terminou com `http_req_failed` em 0,00%, sem nenhum 503.

O `/ready` volta a 200 em 1,4 a 3,5 s depois do Ready do `postgres-0`: com o pod fora do Service, a única requisição que chega ao pool é a da readiness, de 5 em 5 s, e o tempo medido cabe nesse período. A latência máxima de até 4,1 s deixa 0,9 s de folga até o limite de 5 s. Os 503 passaram de 8 para 30 ou 31: cada um sai em cerca de 1 s em vez de esperar na fila, e a API segue no Service até a readiness falhar 3 vezes seguidas.

## Perda de um nó

`tests/node-loss/run.sh` roda no workflow `drills`, uma vez por mês e em PR que mexa no ensaio. Num ambiente criado pelo `bootstrap.sh`, ele mata um agente por vez com `docker kill`, com 8 `GET` e 2 `POST` por segundo no prod, por HTTPS e com uma conexão nova por requisição. O nó fica fora até os pods dele serem despejados e volta com `docker start`.

O ensaio lê onde cada pod está e, antes de cada caso, move Traefik, CoreDNS e API para que o nó morto tenha só o papel daquele caso. Os casos do Traefik e da API usam o mesmo agente; o do Postgres, o agente do volume. Se o volume nasceu no nó do control plane, o Postgres é recriado num agente. O nó do control plane nunca é morto. Salvo onde está escrito, os runs desta seção são no K3s 1.35.12, com o Traefik 3.8.1.

### Com a tolerância padrão

Medido em quatro rodadas ([51859968433](https://github.com/theunrealryan/homelab-k8s/actions/runs/51859968433), [51864204258](https://github.com/theunrealryan/homelab-k8s/actions/runs/51864204258), [51868013352](https://github.com/theunrealryan/homelab-k8s/actions/runs/51868013352) e [51872351725](https://github.com/theunrealryan/homelab-k8s/actions/runs/51872351725)), nesta ordem nas colunas:

| Nó morto | Fora de 2xx enquanto durou | Tráfego de volta, desde a morte do nó | O que trouxe de volta |
| --- | --- | --- | --- |
| Do Traefik, réplica única | mais de 99% | 362, 375, 362 e 362 s | O despejo do pod, sem o nó |
| De uma das 2 réplicas da API | 50% | 55, 47, 51 e 50 s | O nó `NotReady`, que tira o pod do Service |
| Do Postgres do prod | 100% | 11, 16, 18 e 18 s depois de o nó voltar | Só o nó |

O nó aparece `NotReady` de 45 a 53 s depois de morto. Os pods dele são apagados 300 s mais tarde, o `tolerationSeconds` padrão, e só então o Deployment cria outros.

- **Traefik:** o pod novo ficou `Ready` aos 353, 364, 349 e 359 s. Os 3 a 13 s seguintes são do load balancer do k3d: sem Traefik os três nós recusam a conexão, o nginx marca todos como fora (`no live upstreams`) e só tenta de novo depois do `fail_timeout` de 10 s.
- **API:** o PDB e o spread não evitam a falha, porque o Traefik continua mandando metade das requisições ao pod morto. Os erros são timeouts de 5 s do cliente. A réplica nova só veio aos 350 a 357 s. Até o nó voltar, de 48 a 55 das cerca de 3.800 requisições de cada rodada passaram de 1 s, porque o load balancer seguiu tentando o nó morto (`upstream timed out`, com `proxy_connect_timeout` de 2 s).
- **Postgres:** o `postgres-0` fica em `Terminating`, e o StatefulSet não cria outro enquanto o antigo existir. O volume `local-path` também só existe naquele nó. As réplicas da API saem do Service em 14 a 19 s, e a resposta é 503.

Prometheus, Loki, Alertmanager e o Postgres do dev também são StatefulSets e ficaram presos do mesmo jeito quando estavam no nó morto. Sem o Prometheus, nenhum alerta é avaliado.

As 4.932 escritas confirmadas com 201 estavam no banco no fim de cada rodada, e tudo ficou pronto de 15 a 51 s depois de o nó voltar. O `docker kill` mata os processos, mas o cache de página do host continua: isso não prova que a escrita sobrevive a uma perda de energia.

### Com 30 s de tolerância no Traefik

`infra/terraform/traefik.tf` deixa o Traefik num nó `not-ready` ou `unreachable` por 30 s, em vez de 300, e desiste em 1 s de abrir conexão com um pod (`dialTimeout`, 30 s por padrão). O mesmo ensaio só com essas duas mudanças, nos runs [51872557709](https://github.com/theunrealryan/homelab-k8s/actions/runs/51872557709), [51899422751](https://github.com/theunrealryan/homelab-k8s/actions/runs/51899422751) e [51903680588](https://github.com/theunrealryan/homelab-k8s/actions/runs/51903680588). O terceiro mediu tudo isto e foi reprovado depois, na troca do PVC de dumps ([Quando o nó do Postgres não volta](#quando-o-nó-do-postgres-não-volta)):

| Nó do Traefik morto | Antes, 4 rodadas | Com 30 s, 3 rodadas |
| --- | --- | --- |
| Pod despejado | 346 a 352 s | 76, 87 e 81 s |
| Pod novo `Ready` em outro nó | 349 a 364 s | 80, 100 e 94 s |
| Prod sem resposta | 362 a 375 s | 80, 107 e 95 s |

O que sobra é a detecção do nó morto (46 a 58 s), os 30 s da tolerância e a subida do pod, que levou de 4 a 13 s.

Com o CoreDNS no mesmo nó morto, numa rodada no K3s 1.35.5 com o Traefik 3.6.13 ([51897522951](https://github.com/theunrealryan/homelab-k8s/actions/runs/51897522951)), o prod voltou em 83 s, e o CoreDNS só aos 350 s. A falta do DNS não segura a volta do Traefik, e por isso o CoreDNS ficou com a tolerância padrão.

No caso da API, o `dialTimeout` sozinho não muda quanto falha: 257 de 510 requisições em 51 s, 209 de 416 em 42 s e 250 de 494 em 50 s. Muda a resposta, que passa de um timeout de 5 s no cliente para um 504 do Traefik. O caso do Postgres ficou igual, com o tráfego de 13 a 34 s depois de o nó voltar.

Duas mudanças ficaram de fora. Uma segunda réplica do Traefik teria o próprio balde de rate limit, e os 400 req/s por host virariam 800 ([ADR 0006](adr/0006-rate-limit-global-por-host.md)). E o `node-monitor-grace-period`, que encurtaria a detecção, só muda recriando o cluster e pode dar por morto um nó que só está lento.

### Com o retry na API

O middleware `tasks-api-retry` (`k8s/base/api-retry.yaml`) faz até 4 tentativas, e só quando o Traefik não chegou a mandar a requisição ao pod. Um `POST` já enviado não é repetido. O caso da API, com 10 requisições por segundo:

| Run | K3s e Traefik | Retry | Falharam | Enquanto durou | 2xx acima de 1 s, até o nó voltar |
| --- | --- | --- | --- | --- | --- |
| [51872557709](https://github.com/theunrealryan/homelab-k8s/actions/runs/51872557709) | 1.35.12 e 3.8.1 | não | 257 (50%) | 51 s | 55 |
| [51899422751](https://github.com/theunrealryan/homelab-k8s/actions/runs/51899422751) | 1.35.12 e 3.8.1 | não | 209 (50%) | 42 s | 52 |
| [51903680588](https://github.com/theunrealryan/homelab-k8s/actions/runs/51903680588) | 1.35.12 e 3.8.1 | não | 250 (51%) | 50 s | 46 |
| [51872717784](https://github.com/theunrealryan/homelab-k8s/actions/runs/51872717784) | 1.35.12 e 3.8.1 | sim | 33 (7%) | 50 s | 286 |
| [51899601348](https://github.com/theunrealryan/homelab-k8s/actions/runs/51899601348) | 1.35.12 e 3.8.1 | sim | 40 (8%) | 53 s | 265 |
| [51903768016](https://github.com/theunrealryan/homelab-k8s/actions/runs/51903768016) | 1.35.12 e 3.8.1 | sim | 27 (6%) | 47 s | 267 |
| [51897522951](https://github.com/theunrealryan/homelab-k8s/actions/runs/51897522951) | 1.35.5 e 3.6.13 | sim | 30 (6%) | 50 s | 283 |

Quase todas as que ainda falham são 504: tiveram as 4 tentativas no pod morto, porque as requisições simultâneas se alternam entre os pods. As que passaram na segunda tentativa ou depois demoram mais de 1 s, e por isso as lentas aumentam: elas gastam o orçamento de latência em vez do de disponibilidade.

`tests/ingress/retry.sh` repete isso no CI, com um destino morto e um vivo, nas duas versões do Traefik. De 200 `POST` simultâneos, 50 falham com 2 tentativas e 13 com 4, e o teto é 28. Em 10 `POST` seguidos, cada um chegou ao destino uma vez, com o corpo inteiro. No ensaio do run 51899601348, as 1.769 escritas confirmadas estavam no banco uma vez só.

O retry não cobre uma conexão que o Traefik já tinha aberta com o nó morto. A requisição sai por ela, pode ter chegado, e espera até o cliente desistir.

### Quando o nó do Postgres não volta

O fim do ensaio mata o nó do Postgres de novo e segue o [runbook](runbooks/backup.md#o-nó-não-volta): tira o nó do cluster, sobe o Postgres vazio em outro e restaura um dump tirado antes da queda. O prod voltou a gravar 134, 139 e 135 s depois de o nó morrer, sem contar o tempo de alguém perceber e achar o dump. Nos dois primeiros runs, as 1.679 e 1.713 tarefas do dump voltaram, e a gravada depois dele se perdeu. No segundo, o ensaio foi até o fim do runbook: recriou o PVC de dumps, fez um backup e passou no `prod-preflight.sh`. Com o nó fora, só o Loki continuou parado, porque o volume dele estava lá.

O terceiro run parou porque o ensaio apagava o PVC `postgres-backups` sem olhar o nó. O PVC estava num nó saudável, o pod concluído do último backup o segurou em `Terminating`, e o comando estourou os 120 s. O ensaio passou a seguir a condição do runbook: só apaga se ele era do nó morto.

### O que o ensaio exige

O ensaio reprova se os pods do nó morto não forem despejados, se o prod não responder com o nó fora nos casos do Traefik e da API, se algo não voltar com o nó, se uma escrita confirmada sumir ou for gravada duas vezes, se mais de 25% das requisições falharem nos 40 s depois da morte do nó da API, se o restore não trouxer exatamente o dump, se o `prod-preflight.sh` recusar o prod restaurado ou se, sem o nó, faltar algo que não dependia do disco dele. As durações são só relatadas.

## HPA sob carga

`loadtest/hpa.js`: k6 nativo no host, 30 s de aquecimento a 10 req/s e depois 300 req/s constantes em `GET /tasks` por 180 s, no prod (HPA de 2 a 4 réplicas). Os limites do script reprovam a rodada com p99 acima de 300 ms ou mais de 0,5% de falhas na fase de carga, ou com qualquer iteração descartada na rodada inteira, quando o k6 não consegue manter a taxa. O limite das iterações descartadas entrou depois das rodadas desta seção, e as tabelas trazem todas elas, inclusive as que algum limite reprova. Cada rodada começou com o HPA de volta em 2 réplicas. Foram três rodadas com liveness de timeout 5 s e 6 falhas, a configuração da época, e três com a anterior (2 s e 3 falhas), aplicada com `kubectl patch` e revertida no fim. As duas sondas eram `GET /health`; a de hoje é `GET /metrics` ([Liveness na porta de métricas](#liveness-na-porta-de-métricas-em-2112)).

| Liveness | Rodada | Requisições | Fora de 2xx | Iterações descartadas | p95 / p99 no k6 | p95 no servidor | Restarts |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Timeout 5 s, 6 falhas | 1 | 54.001 | 0 | 0 | 54 ms / 147 ms | 7 ms | 0 |
| | 2 | 53.052 | 0 | 949 | 1,9 s / 3,2 s | 32 ms | 0 |
| | 3 | 54.001 | 0 | 0 | 31 ms / 84 ms | 8 ms | 0 |
| Timeout 2 s, 3 falhas | 1 | 53.662 | 0 | 339 | 452 ms / 895 ms | 33 ms | 0 |
| | 2 | 47.950 | 12.951 (27%) | 6.050 | 10,5 s / 11,5 s | 183 ms | 6 |
| | 3 | 53.904 | 0 | 96 | 228 ms / 566 ms | 20 ms | 0 |

O HPA chegou a 4 réplicas, o máximo, em todas as rodadas. O p95 no servidor vem do histograma do Flask no Prometheus e mede só o tempo dentro da aplicação; o restante da latência vista pelo k6 passa fora do Flask, no próprio k6, na rede, no Traefik ou na fila do gunicorn.

O k6 e o cluster dividem o mesmo notebook, e por isso as rodadas variam. Na rodada 2 do liveness de 5 s e 6 falhas, a mesma carga gastou cerca de 50% mais CPU por réplica que nas outras duas, e a latência subiu sem nenhuma falha. Com o liveness anterior, a saturação virou restart: na rodada 2, o kubelet matou pods que só estavam lentos, a capacidade caiu no pico e 27% das requisições falharam. Três rodadas por configuração mostram que esse restart acontece, mas não com que frequência. A rodada 2 do liveness de 5 s e 6 falhas também ficou acima do limite de latência do k6 (`p(99)<300`) e descartou 949 iterações: sem restart, mas fora do SLO de latência.

### Cinco rodadas com o liveness atual

Liveness de 5 s e 6 falhas em `GET /health`, a sonda daquele dia. Em 14/12/2026, por HTTPS na 8443, com o mesmo `hpa.js` e as NetworkPolicies de saída da plataforma já aplicadas. Cada rodada começou 30 s depois de o HPA voltar a 2 réplicas prontas. Os números são da fase de carga, sem o aquecimento, menos as iterações descartadas, que contam a rodada inteira.

| Rodada | Requisições | Erros no k6 | Iterações descartadas | Mediana | p95 | p99 | Réplicas | Restarts |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 53.826 | 0 | 175 | 12 ms | 322 ms | 794 ms | 4 | 0 |
| 2 | 54.000 | 0 | 0 | 6 ms | 34 ms | 112 ms | 4 | 0 |
| 3 | 51.448 | 70 | 2.552 | 11 ms | 4,8 s | 7,7 s | 4 | 0 |
| 4 | 53.948 | 0 | 53 | 11 ms | 127 ms | 351 ms | 4 | 0 |
| 5 | 54.001 | 0 | 0 | 6 ms | 33 ms | 62 ms | 4 | 0 |
| Mediana (mín. a máx.) | 53.948 (51.448 a 54.001) | 0 (0 a 70) | 53 (0 a 2.552) | 11 ms (6 a 12) | 127 ms (33 ms a 4,8 s) | 351 ms (62 ms a 7,7 s) | 4 | 0 |

Os 70 erros da rodada 3 foram 41 timeouts de 10 s do k6 e 29 conexões fechadas (EOF). No Traefik, nenhuma rodada teve resposta 5xx; na rodada 3 apareceu a série do código 499, de cliente que desistiu. A razão de requisições acima de 300 ms gravada pelas regras chegou a 14,45% nas janelas de 5 min a 2 h às 19:03:30 UTC, no começo da rodada 1, quando elas só tinham o tráfego dela, e caiu para 9,64% na avaliação seguinte. O `BurnFast` pede as janelas de 1 h e de 5 min acima de 14,4% por 2 min e não disparou; na outra dupla dele, a janela de 6 h estava em 2,15%, abaixo dos 6%. Na rodada 3, a de 1 h chegou a 8,65%, às 19:24 UTC. O `TasksApiLatencyBudgetBurnSlow` disparou às 19:38:30 UTC e chegou ao sink. Com as regras de hoje, que tiram o 499 da latência, a razão no momento do disparo fica igual (3,8% em 1 d e 5,9% em 2 h): a série do 499 nasceu durante a rodada, e o `rate` não conta o primeiro valor de uma série. Foi queima planejada, como prevê a [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md).

Nada mudou na configuração entre as rodadas, e o p99 do k6 passou de 300 ms em três das cinco. A rodada única de 299 ms citada nos SLOs não bastava para dizer se 300 req/s cabem na meta de latência neste notebook: a mediana de cinco é 351 ms, com faixa de 62 ms a 7,7 s.

### Cinco rodadas com 4 réplicas desde o início

Nas cinco rodadas acima, o maior p99 em janelas de 1 min foi de 241 ms dentro da aplicação e de 5 s no Traefik, o maior bucket do histograma, os dois na rodada 3. As réplicas 3 e 4 ficaram prontas de 36 a 91 s depois do degrau para 300 req/s, que começa 30 s depois do início do k6, pelos horários de criação e de prontidão dos pods no kube-state-metrics. Para separar essa subida do resto, as cinco rodadas foram repetidas com o HPA do prod em `minReplicas: 4`, aplicado com `kubectl patch` às 20:50:56 UTC de 14/12/2026 e revertido às 00:30:29 UTC de 15/12. Foi uma janela de teste planejada, como prevê a [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md): o Application ficou `OutOfSync`, e o `ArgoAppOutOfSync` disparou às 21:52 e resolveu às 00:32.

| Rodada | Requisições | Erros no k6 | Iterações descartadas | Mediana | p95 | p99 | Réplicas | Restarts |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 53.809 | 0 | 191 | 9 ms | 242 ms | 615 ms | 4 | 0 |
| 2 | 53.964 | 0 | 36 | 7 ms | 57 ms | 234 ms | 4 | 0 |
| 3 | 54.000 | 0 | 0 | 7 ms | 50 ms | 115 ms | 4 | 0 |
| 4 | 53.974 | 0 | 26 | 8 ms | 98 ms | 247 ms | 4 | 0 |
| 5 | 54.001 | 0 | 0 | 6 ms | 24 ms | 51 ms | 4 | 0 |
| Mediana (mín. a máx.) | 53.974 (53.809 a 54.001) | 0 | 26 (0 a 191) | 7 ms (6 a 9) | 57 ms (24 a 242 ms) | 234 ms (51 a 615 ms) | 4 | 0 |

Com as 4 réplicas prontas desde o início, o p99 do k6 passou de 300 ms em uma rodada de cinco, contra três de cinco com o HPA começando em 2 na série de cima, e a mediana caiu de 351 ms para 234 ms, sem erro nem restart. As duas séries rodaram uma depois da outra, de 14/12 a 15/12, e é só esse par que dá para comparar; as faixas se sobrepõem (51 a 615 ms contra 62 ms a 7,7 s), e cinco rodadas por série não separam as duas configurações com folga. A variação diminuiu, mas continuou: três rodadas ainda descartaram iterações (191, 36 e 26), e, na rodada 1, o p99 de 1 min no Traefik chegou a 1,1 s, enquanto o da aplicação ficou em até 135 ms e a CPU da VM do Docker Desktop, onde rodam os nós, em até 66%. Esse tempo a mais passa fora do Flask: na rede até o pod, na fila do gunicorn ou no próprio Traefik.

As séries com 4 réplicas e com o HPA começando em 2 medem coisas diferentes. Com 4 réplicas quentes, o resultado é o da capacidade; com o HPA começando em 2, inclui o tempo até as réplicas 3 e 4 ficarem prontas, que é a elasticidade do HPA por CPU. Só a comparação dentro do mesmo período vale: em 14/12 e 15/12, 4 réplicas ficaram dentro da meta de 300 ms em 4 de 5 rodadas, e o HPA começando em 2, em 2 de 5. Entre dias a comparação não vale. Com o HPA começando em 2 e o mesmo `hpa.js`, o p99 mediano foi de 351 ms em 14/12 para 49,1 ms em 20/12 ([abaixo](#cinco-rodadas-em-2012-com-a-verificação-de-imagem)), uma diferença maior que a de 351 para 234 ms entre as duas configurações no mesmo período. O HPA e o script não mudaram, mas a imagem da API mudou entre os dois dias (promoções de `sha-e150d38` e `sha-ac762aa` em 14/12 e de `sha-8449a52` em 19/12, com dependências novas e ajustes no gunicorn e no acesso ao banco), e o estado do host não foi controlado. Essas causas não foram separadas. Dentro de cada série, com a mesma configuração, o p99 varia de 62 ms a 7,7 s em 14/12 e de 43,2 ms a 2,17 s em 20/12, porque o k6 e o cluster dividem o notebook; esse ruído do host entre rodadas e entre dias domina a diferença entre as configurações. Os 234 ms de 14/12 com 4 réplicas e os 49,1 ms de 20/12 com o HPA começando em 2 não se comparam, e não há série de 4 réplicas em 20/12. A meta de 300 ms continua, porque o SLO mede 30 dias de tráfego e não uma rodada de 180 s; a alternativa registrada na [ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md), sem data, é escalar por requisições por pod ([ADR 0013](adr/0013-politica-de-orcamento-de-erro.md)).

### Cinco rodadas em 20/12 com a verificação de imagem

Em 20/12/2026, das 12:56 às 13:39 UTC, as cinco rodadas foram repetidas no prod com o mesmo `hpa.js`, por HTTPS na 8443, com o procedimento das cinco rodadas de 14/12: o HPA começando em 2 réplicas, 2 pods prontos e mais 30 s antes de cada rodada, sem tocar no HPA nem no Deployment. O cluster era o k3d do notebook, com a verificação de imagem na admissão do `tasks-prod` (policy-controller no `cosign-system`) e nenhuma VM do VirtualBox ligada (`VBoxManage list runningvms` vazio antes de cada rodada). Os números são da fase de carga, e as iterações descartadas contam a rodada inteira. O degrau começa 30 s depois do início do k6.

| Rodada | Início (UTC) | Requisições | Falhas | Iterações descartadas | p95 | p99 | Degrau até `Ready`, réplicas 3 e 4 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 12:56:36 | 53.222 | 0 | 779 | 984 ms | 2,17 s | 58 s e 56 s |
| 2 | 13:06:24 | 54.001 | 0 | 0 | 18,4 ms | 49,1 ms | 55 s e 60 s |
| 3 | 13:16:14 | 54.001 | 0 | 0 | 19,5 ms | 52,2 ms | 50 s e 56 s |
| 4 | 13:26:04 | 54.000 | 0 | 0 | 19,8 ms | 46,6 ms | 31 s e 36 s |
| 5 | 13:35:51 | 54.000 | 0 | 0 | 16,1 ms | 43,2 ms | 45 s e 50 s |
| Mediana (mín. a máx.) | | | 0 | 0 (0 a 779) | 19,5 ms (16,1 ms a 984 ms) | 49,1 ms (43,2 ms a 2,17 s) | 31 a 60 s |

Só a rodada 1 passou de 300 ms. Nela, uma das duas réplicas novas foi para o `k3d-homelab-agent-1` e baixou a imagem (`Pulling` às 12:57:43, `Pulled` às 12:57:53); a outra e as oito das rodadas 2 a 5 rodaram no `k3d-homelab-server-0`, onde a imagem já estava. O degrau até `Ready` da rodada 1 (58 e 56 s) ficou na faixa das rodadas 2 e 3 (50 a 60 s). O p99 mediano ficou em 49,1 ms. As cinco rodadas de 14/12, com o mesmo `hpa.js` e o HPA também começando em 2, deram 351 ms, mas são de outro dia, com outra imagem da API e outro estado do host, e a diferença não foi isolada (ver [acima](#cinco-rodadas-com-4-réplicas-desde-o-início)). Nos dois dias, o tempo do degrau até `Ready` conta do começo da fase de 300 req/s, 30 s depois do início do k6: 36 a 91 s em 14/12, pelo kube-state-metrics, e 31 a 60 s em 20/12, pelos eventos do Kubernetes.

Durante a rodada 1, o `TasksApiLatencyBudgetBurnFast` (`critical`) disparou às 13:00:29 UTC e resolveu às 13:07:59 UTC (`startsAt` e `endsAt` no log do `alert-sink`); o sink recebeu o `firing` às 13:01:03 e o `resolved` às 13:11:03. Foi queima planejada, como prevê a [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md): teste de carga no prod, registrado aqui com o horário, sem silenciar o alerta. As rodadas 2 a 5 não geraram alerta de SLO no sink.

O tempo de cada fase, com a verificação de imagem, está logo abaixo.

#### Fases do scale-up

O atraso foi dividido em fases em 20/12/2026, com o mesmo `loadtest/hpa.js` no prod, cada rodada com o HPA começando em 2 réplicas, em k3d no notebook, sem VM do VirtualBox rodando e com a verificação de imagem na admissão. Foram dois conjuntos: três rodadas (seis réplicas novas) e cinco rodadas (dez), estas das 12:56 às 13:39 UTC. Os horários do Kubernetes têm resolução de 1 s, e o degrau começa 30 s depois do início do k6, pelo aquecimento a 10 req/s. Contado do início do k6, as três rodadas tiveram detecção de 41 a 56 s e total de 59 a 77 s.

| Fase | 3 rodadas, mín a máx (s) | 5 rodadas, mín a máx (s) |
|---|---|---|
| Degrau de 300 req/s até o `SuccessfulRescale` do HPA | 11 a 26 | 15 a 39 |
| `SuccessfulRescale` até `ScalingReplicaSet` | | 5 a 6 |
| `ScalingReplicaSet` até `SuccessfulCreate` | | 5 a 12 |
| `creationTimestamp` até `PodScheduled` | | 5 a 6 |
| `SuccessfulRescale` até `PodScheduled` | 9 a 18 | 10 a 18 |
| `PodScheduled` até `Initialized` (imagem e `initContainer` `migrate`) | 3 a 10 | 2 a 13 |
| `Initialized` até `Ready` | 2 a 6 | 2 a 8 |
| Degrau até `Ready` | 29 a 47 | 31 a 60 |

Nas cinco rodadas, o `SuccessfulCreate` e o `PodScheduled` caem no mesmo segundo nas dez réplicas, e o `creationTimestamp` vem de 5 a 6 s antes deles. A réplica 4 é criada de 5 a 6 s depois da 3.

O `policy.sigstore.dev`, o webhook da verificação de imagem ([ADR 0010](adr/0010-verificacao-de-imagem-no-prod.md)), está nesse caminho. Pela métrica do apiserver, a validação levou em média de 5,1 a 5,7 s por rodada, nas 2 criações de pod (CREATE) e nas 3 a 4 atualizações do Deployment e do ReplicaSet (UPDATE), com o p99 no bucket de 2,5 a 10 s e nenhuma rejeição nova durante as rodadas; a mutação levou em média de 8 a 47 ms. No log do webhook, cada pod tem duas validações da mesma imagem, a do container `api` e a do `initContainer` `migrate`, de 2,5 a 3,1 s uma depois da outra.

Pelos horários, cada rodada passa por uma validação do ReplicaSet (os 5 a 6 s entre o `SuccessfulRescale` e o `ScalingReplicaSet`) e por uma validação de CREATE por pod, em série: o CREATE da réplica 4 começou depois do retorno do CREATE da réplica 3. Do `SuccessfulRescale` ao `PodScheduled` passaram 10 a 12 s na réplica 3 e 16 a 18 s na réplica 4, de 20% a 32% e de 27% a 44% do degrau até `Ready`. A leitura vem dos horários do log do webhook e dos eventos.

A partida do pod, do `PodScheduled` até `Ready`, levou 4 a 6 s nas rodadas 2 a 5. Na rodada 1 levou 13 e 21 s: a réplica de 21 s foi para o `k3d-homelab-agent-1` e baixou a imagem (10 s entre `Pulling` e `Pulled`), e a de 13 s já tinha a imagem no nó.

A detecção do HPA (15 a 39 s) foi a maior fase em 9 das 10 réplicas. A admissão (10 a 18 s do `SuccessfulRescale` ao `PodScheduled`) foi a segunda em 8 delas, a maior na réplica 4 da rodada 4 e, na réplica da rodada 1 que baixou a imagem, ficou atrás da partida do pod (12 contra 21 s). O p99 do k6 ficou entre 59 e 94 ms nas três rodadas do primeiro conjunto, sem falha (0 de 54.000 requisições em cada), e uma descartou 2 iterações.

#### Por que a mesma imagem é verificada duas vezes

A leitura do código da v0.15.1 do policy-controller (com o cosign v3.0.5 que ele usa), em 20/12/2026, explicou a repetição. O cache por imagem, UID e `ResourceVersion` da política é consultado em `ValidatePolicy`, em `pkg/webhook/validator.go`, mas `FromContext`, em `pkg/webhook/cache.go`, devolve o `NoCache` (`pkg/webhook/nocache.go`, cujo `Get` retorna sempre `nil`) quando o contexto não traz um cache, e nenhum código do repositório chama `webhook.ToContext`; a única implementação de `ResultCache` é o `NoCache`. Cada validação refaz o caminho do atestado: com `enable-oci11`, `validAttestations` (`pkg/webhook/validation.go`) tenta `discoverAttestationsOCI11` e, se falhar ou não achar, cai em `VerifyImageAttestations` do cosign. Com `signatureFormat: bundle` na política, os dois listam os referrers do digest. A raiz do TUF não se repete a cada validação, porque `GetTrustedRoot` (`pkg/tuf/repo.go`) a guarda em memória até o período de resync. `validatePodSpec` verifica `initContainers` e depois `containers`, uma lista de cada vez, e só dentro de cada lista os containers vão em paralelo. Por isso o `migrate` e o `api`, com a mesma imagem, pagam a validação inteira duas vezes em série. No log do webhook, as duas validações do mesmo pod ficaram de 2,5 a 3,1 s uma da outra, e a política `static` do Postgres levou 4 ms. A leitura não separou quanto dos 2,5 s vai para a rede até o `ghcr.io` e quanto para a verificação do bundle, porque o log em nível `info` não marca o tempo por etapa.

### Uma rodada de 300 s em 20/12, sem controle

Em 20/12/2026, das 22:35:22 às 22:40:54 UTC, o `hpa.js` rodou uma vez no prod com a fase de 300 req/s em 300 s, e não em 180 s, para dar movimento ao painel do Grafana. O procedimento das séries acima não foi seguido: o navegador e o Grafana estavam abertos no mesmo notebook, e houve uma rodada só. Os números são da rodada inteira, com o aquecimento.

| Requisições | Taxa | Falhas | Iterações descartadas | p99 | Réplicas | Restarts |
| --- | --- | --- | --- | --- | --- | --- |
| 83.242 | 251,5/s | 8,18% | 7.059 | 10 s (timeout do k6) | 4 | 1 |

O restart foi da sonda de liveness. Uma réplica criada pelo HPA às 22:36:33 falhou no `/health` (timeout de 5 s) seis vezes seguidas entre 22:39 e 22:40, o `failureThreshold`, e o kubelet reiniciou o container às 22:40:08, pelo `prober_probe_total` no Prometheus e pelo `Handling signal: term` do gunicorn no Loki. O gunicorn sai com código 0 no SIGTERM, e por isso o kube-state-metrics registra o término como `Completed`; a memória do container ficou em 57 MB, com limite de 384 MB. As réplicas disponíveis chegaram a 1 durante a rodada. A duração maior e o estado do host mudaram juntos, e a causa da saturação não foi separada.

O `TasksApiLatencyBudgetBurnFast` disparou às 22:38:59 UTC e o `TasksApiAvailabilityBudgetBurnFast` às 22:41:29, os dois `critical`, e resolveram às 23:10:59 e às 23:10:29. O `TasksApiLatencyBudgetBurnSlow` disparou às 22:54:29 e resolveu às 00:40:59 de 21/12. O `alert-sink` recebeu o `firing` e o `resolved` dos três. Foi queima planejada, como prevê a [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md).

### Liveness na porta de métricas, em 21/12

Em 21/12/2026, das 20:14 às 22:14 no horário local (UTC-3), a sonda de liveness foi medida no dev (`tasks-dev`, 1 réplica, limite de 1 CPU por container pela `LimitRange`) com o `hpa.js` em 300 req/s por 300 s, aquecimento incluído. A rodada de 300 s de 20/12 foi no prod, com 4 réplicas, e o dev satura de outro jeito: com 1 réplica, o pod ficou em 997m de CPU durante as rodadas. Os números são da rodada inteira, com o aquecimento; o p99 é o da fase de carga. Antes de cada rodada o pod estava `Ready` havia pelo menos 60 s. O `/ready` do prod foi lido a cada 5 s durante todas elas.

O k6 por `https://tasks.dev.localhost:8443` não passou de 250 VUs. A primeira tentativa, sem limite de VUs (o padrão do script é 1.500), foi parada aos 62 s: o `serverlb` do k3d, um nginx com `worker_connections` de 1.027 por worker e duas conexões por cliente, registrou `worker_connections are not enough` e o `/ready` do prod também parou de responder (3 leituras seguidas com código 000). Como o ingress é o mesmo do dev e do prod, as rodadas por essa porta passaram a ter `MAX_VUS=250`. Com 250 VUs e cerca de 190 req/s a fila na API fica em torno de 1,3 s, abaixo do timeout de 5 s da sonda.

| Rodada | Caminho do k6 | Início | Requisições | Falhas | Iterações descartadas | p99 | Restarts | Falhas de Liveness | Falhas de Readiness |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| b1 | `:8443`, 250 VUs | 20:17 | 64.311 | 0 | 25.990 | 1,37 s | 0 | 0 | 0 |
| b2 | `:8443`, 250 VUs | 20:25 | 63.116 | 0 | 27.186 | 1,53 s | 0 | 0 | 0 |
| b3 | `:8443`, 250 VUs | 20:33 | 63.949 | 0 | 26.352 | 1,34 s | 0 | 0 | 0 |

Sem restart nas três, o k6 foi apontado para o Service do dev por `kubectl port-forward svc/tasks-api 18080:80` (`BASE=http://127.0.0.1:18080`), com até 1.500 VUs. Esse caminho não passa pelo `serverlb`, pelo Traefik nem pelo rate limit, e nenhuma das 199 leituras do `/ready` do prod falhou nas três rodadas. Com a sonda de antes, `GET /health` na porta `http`:

| Rodada | Início | Requisições | Falhas | Iterações descartadas | p99 | Restarts | Falhas de Liveness | Falhas de Readiness |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| c1 | 20:40 | 51.141 | 38.287 | 39.161 | 10,0 s | 1 | 6 | 18 |
| c2 | 20:47 | 52.020 | 37.966 | 38.282 | 10,0 s | 1 | 6 | 19 |
| c3 | 21:40 | 49.232 | 38.931 | 41.069 | 10,1 s | 1 | 6 | 18 |

As três repetem o padrão do prod em 20/12: p99 no timeout de 10 s do k6, 6 falhas de Liveness seguidas e 1 restart, com o evento `Container api failed liveness probe, will be restarted`. Com `livenessProbe` em `GET /metrics` na porta `metrics`, mesmos tempos (período 10 s, timeout 5 s, 6 falhas), aplicada só no dev com `kubectl apply -k`:

| Rodada | Início | Requisições | Falhas | Iterações descartadas | p99 | Restarts | Falhas de Liveness | Falhas de Readiness |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| d1 | 21:48 | 60.383 | 39.070 | 29.919 | 11,2 s | 0 | 0 | 66 |
| d2 | 21:56 | 64.797 | 14.430 | 25.504 | 10,0 s | 0 | 0 | 62 |
| d3 | 22:03 | 61.082 | 24.231 | 29.219 | 10,8 s | 0 | 0 | 63 |

O pod não reiniciou em nenhuma das três e ficou fora do Service, pela readiness, durante a maior parte de cada rodada. As falhas do k6 caíram de cerca de 38 mil para 14 mil a 39 mil, mas a comparação é entre 3 rodadas e 3 rodadas, num pod só, e a variação entre rodadas (14.430 a 39.070) é maior que a diferença entre as médias; o que as duas séries separam é o restart. No `/ready` do prod, 1 leitura de 64 deu código 000 (21:51:48, 4 ms) durante a d1; as outras 194 leituras das três rodadas deram 200, e a causa dessa leitura não foi investigada.

Para ver se a sonda nova ainda reinicia um pod travado, o worker do gunicorn foi congelado com `SIGSTOP` por `kubectl exec` (Python na própria imagem, sem `kill`):

| Teste | O que foi feito | Resultado |
| --- | --- | --- |
| A | `SIGSTOP` uma vez no worker (PID 8) | O master do gunicorn matou o worker 31 s depois (`timeout` padrão de 30 s) e subiu outro (PID 265) em 31,5 s. Restarts: 0. Falhas de Liveness: 3 |
| B | `SIGSTOP` repetido a cada 50 ms em todo worker novo | O worker 265 ficou parado, o master subiu o 294 em 31 s e ele foi parado também. O kubelet reiniciou o container 86 s depois do primeiro congelamento (`Killing` às 01:14:27 UTC, congelamento às 01:13:01), com 6 falhas de Liveness |

Os 86 s passam dos 60 s do `failureThreshold` (6 falhas a cada 10 s); a diferença não foi isolada. O `timeout` do gunicorn cobre um worker congelado uma vez (teste A) antes de a sonda chegar a 6 falhas, e a sonda só reinicia quando o travamento se repete ou o master não consegue substituir o worker (teste B).

A sonda na porta `metrics` não percebe todas as threads do worker presas com o processo vivo: o servidor de métricas do `wsgi.py` roda em thread própria e responde `200` mesmo com as quatro threads de requisição ocupadas. Pelo código, o que cobre esse caso hoje:

- `statement_timeout=5000` e `timeout=1` do pool em `app/tasks_api/store.py` limitam a espera de uma thread no banco; o `/ready` usa `pool.connection(timeout=2)` e devolve 503, e a readiness tira o pod do Service depois de 3 falhas seguidas (período de 5 s).
- O `timeout` de 30 s do gunicorn não mata um worker de threads presas: no gunicorn 27.0.1 do dev, o `notify()` do worker `gthread` é chamado só no laço da thread principal (`workers/gthread.py`, linhas 417 e 446).
- O `TasksApiNoReplicasAvailable` dispara com menos de 1 réplica disponível por 2 min, e os alertas de queima de orçamento (`TasksApiAvailabilityBudgetBurnFast` e `TasksApiLatencyBudgetBurnFast`) pelo que o Traefik vê. O `TasksApiTargetDown` não dispara com threads presas, porque a coleta da porta `metrics` continua respondendo.
- Uma conexão perdida sem RST solta a thread em 5,06 s pelo `tcp_user_timeout=5000` ([Falha rápida sem banco](#falha-rápida-sem-banco)). Ele só vale para dados enviados e não confirmados; a espera por uma resposta já confirmada fica com os `keepalives` (`keepalives_idle=30`, `keepalives_interval=5` e `keepalives_count=3`).

## Arquivamento de WAL e recuperação no dev

A decisão está na [ADR 0020](adr/0020-arquivamento-de-wal-e-pitr-no-dev.md) e o uso em [Backup e recuperação](backup-dr.md#arquivamento-de-wal-e-recuperação-para-um-instante-dev). O `kubectl kustomize k8s/overlays/prod` rendeu 802 linhas com o mesmo sha256 (`971e30a8…`) na `origin/main` e na branch que trouxe o componente.

### RPO e tamanho dos segmentos

O `archive_timeout=60` fecha um segmento 60 s depois da última troca, se houve atividade. A [documentação](https://www.postgresql.org/docs/18/runtime-config-wal.html) diz que valores de um minuto ou por aí costumam ser razoáveis. O que ainda não saiu do `pg_wal` para o arquivo é, no máximo, o que foi gravado nos últimos 60 s mais o tempo de comprimir e gravar o segmento: o RPO é de 61 s, para quem perde o volume de dados e mantém o arquivo. Medido no CI (run 50951000940), sem forçar a troca: 55,2 s entre o commit e o segmento arquivado.

O custo de encurtar é o segmento forçado, que tem 16 MiB mesmo quase vazio. Medido com a imagem do repositório: um segmento de 16 MiB de zeros vira 16.303 bytes com `gzip` no nível padrão, e os segmentos quase vazios do teste ficaram em 16,4 a 22,6 KB. O nível 1 deu 73.204 bytes, pior que o padrão. Com atividade em todo minuto, são 1.440 segmentos por dia, 22,7 MiB. Com 10 s seriam 8.640 e 136 MiB por dia, para uma janela que o cenário de erro lógico não pede.

### RPO logo depois de um reinício

Quem confere o `archive_timeout` é o checkpointer. Logo depois de o servidor iniciar, a primeira espera dele é o `checkpoint_timeout` inteiro, 300 s no padrão. No dev, em 22/12/2026, o Postgres reiniciou às 05:53:19 UTC, uma escrita foi feita às 05:53:30 e o segmento só foi arquivado às 05:58:19; o seguinte saiu 60 s depois. Sem o `checkpoint_timeout=60`, o RPO logo após um reinício era de 5 min. Uma base tirada nesse intervalo acorda o checkpointer, e por isso o `from-scratch`, que tira uma base assim que o banco sobe, não mostrava o atraso.

O `tests/pitr/restart-rpo.sh` sobe a imagem com os `args` do overlay do dev, reinicia, grava e exige o arquivamento em até 75 s, no job `postgres-check`. Com o padrão de 300 s, falha; com 60 s, arquivou em 59 s em duas rodadas.

### Disco do arquivo de WAL

Medido no Docker, com a imagem do repositório: a base de um banco recém-criado ocupa 47.876 KiB (46,8 MiB, 16 MiB deles de `pg_wal`). 100 mil linhas de `tasks` geraram 19.788.184 bytes de WAL (198 bytes por linha) e 6,06 MB depois do `gzip` (61 bytes por linha, razão de 0,31).

O pico do arquivo, logo antes de a base nova entrar e a mais velha sair, é `2 bases + 2 dias de WAL`:

| Linhas gravadas por dia | WAL comprimido por dia | Pico do arquivo |
| --- | --- | --- |
| 1 mil | 22,7 MiB (só os segmentos forçados) | 139 MiB |
| 100 mil | 28,5 MiB | 151 MiB |
| 1 milhão | 80,9 MiB | 255 MiB |
| 10 milhões (116 por segundo, o dia todo) | 604 MiB | 1.302 MiB |

A conta usa a base de 47 MiB, 22,7 MiB de segmentos forçados por dia e 61 bytes por linha. O orçamento de 1.536 MiB (`ARCHIVE_CAPACITY_MB`, 75% do PVC) comporta até 12 milhões de linhas por dia. O teto físico é maior: um segmento cheio e incompressível a cada minuto seria 22,5 GiB por dia, a partir de 273 KiB/s sustentados, e nenhum PVC de 2 Gi aguenta isso por capacidade.

O `local-path` não aplica o tamanho do PVC: o volume é um diretório do nó, e `df` mostra o disco do nó. Por isso o limite é do próprio `walctl.sh`, que mede só o diretório do identificador em uso com `du` a cada 10 rodadas e, acima do orçamento, descarta a base mais antiga e o WAL que só ela precisava, até sobrar uma. Se uma base e o WAL desde ela já passam do orçamento, ele registra `ERRO` e faz uma base nova na rodada seguinte (no mínimo 1 h depois da anterior), o que permite apagar o WAL anterior. O estouro possível entre duas medições é 10 min de escrita: a folga de 512 MiB cobre até 0,85 MiB/s de WAL comprimido. No Docker, com o orçamento de 1.536 MiB e 3 bases de 47 MiB, o `walctl.sh` manteve as 2 mais novas e apagou os segmentos anteriores ao inicial da mais antiga. Com 2 bases e orçamento de 40 MiB, derrubou o arquivo para 1 base e registrou o `ERRO`.

O diretório de outro identificador fica fora dessa conta e do descarte, então ele ocupa o disco do nó sem limite; a escolha é de propósito, e o `AVISO` do início lembra de apagá-lo à mão quando já não faz falta. Para abrir uma base nova, a mais antiga só é descartada se a nova não couber no orçamento junto com as duas, e nesse caso o `walctl.sh` registra `ERRO`, porque se a nova falhar só resta uma base; o mesmo `ERRO` sai quando uma base nova falha e só resta uma. A base nova precisa existir enquanto as duas antigas ainda estão no disco, então a sobra mínima do orçamento é o tamanho de uma base (47 MiB aqui). Se o `archive_command` falha mesmo assim (disco do nó cheio ou segmento já arquivado com outro conteúdo, por exemplo), o `pg_wal` cresce no volume de dados: com escrita a cada minuto, cada segmento forçado ocupa 16 MiB, e ele cresce 1 GiB em cerca de 64 min. O `local-path` não aplica o 1 Gi do PVC de dados, então o Postgres só para quando o disco do nó enche. O `wal-archiver` registra `ERRO archive_command está falhando`, e o [runbook](runbooks/backup.md#arquivamento-de-wal-falhando-ou-cheio-dev) traz as consultas. O repositório não tem `postgres_exporter`, então não há métrica nem alerta novos; o `pg_stat_archiver` fica à mão no banco.

### Soma da quota do dev

Somando o `wal-archiver` (requests 20m e 64Mi, limits 250m e 128Mi), o limite de CPU do contêiner `postgres` fixado em 750m (requests e limite de memória como na base) e o pod `postgres-pitr` (requests 100m e 128Mi, limits 500m e 512Mi), com o Postgres, a API e o job de backup no ar ao mesmo tempo:

| Recurso | Uso | Quota |
| --- | --- | --- |
| `requests.cpu` | 320m | 1 |
| `requests.memory` | 512Mi | 1Gi |
| `limits.cpu` | 3,5 | 4 |
| `limits.memory` | 1.920Mi | 3Gi |
| `pods` | 4 | 8 |

O `limits.cpu` é o que aperta: a `LimitRange` do dev dá 1 CPU de limite a quem não declara. O Postgres e o arquivador somam 1 CPU (0,75 e 0,25), o mesmo que o contêiner `postgres` tinha sozinho, e o `postgres-pitr` declara 0,5. Um rollout da API soma o pod extra do `maxSurge`, e o pior caso que a [ADR 0003](adr/0003-dev-e-prod-no-mesmo-cluster.md) promete caber é esse rollout com o job de backup no ar: API 1 + API nova 1 + Postgres 0,75 + arquivador 0,25 + backup 1 = 4,0 de 4. O `initContainer` `migrate` não entra na conta: o limite efetivo de um pod é o maior entre a soma dos contêineres e o maior `initContainer`, e os dois valem 1. O `tests/pitr/quota.sh` refaz essa soma com os objetos vivos (Deployment, StatefulSet, CronJob, `LimitRange` e `ResourceQuota`) no passo `pitr no dev` e falha se passar da quota. Sem o 750m, a mesma conta dava 4,25. O `postgres-pitr` junto com esse rollout e o backup somaria 4,5 e não cabe: a quota recusa o pod com `exceeded quota`, e o runbook manda esperar. A quota não foi alterada.

### Recuperação no from-scratch

Medido no run 50951000940 (commit `4760945`), job `from-scratch`: 3 tarefas, 5 criadas (8), instante do banco registrado, 55,2 s de espera pelo arquivamento natural, `DELETE` (3), um commit e `pg_switch_wal()`. A recuperação até o instante anterior ao `DELETE` mostrou 8 tarefas e a posterior mostrou 3, as duas em 4 s (do `kubectl apply` do pod até ele ficar pronto), com `failed_count` do `pg_stat_archiver` em 0 antes e depois. O passo levou 100 s (278 s a 378 s do script) e o job inteiro 485 s, contra 368 s, 393 s, 403 s e 388 s nos quatro runs de `from-scratch` com sucesso que o antecederam. O acréscimo do componente é o passo, 100 s, dos quais 55,2 s são a espera do `archive_timeout`; o orçamento do job para ele era de 180 s. Antes do componente, o mesmo teste falhou no run 50947540862 (commit `4bd2bc1`), com `o StatefulSet postgres de tasks-dev não tem o contêiner wal-archiver`.

Volume de dados perdido: o passo `volume novo do postgres no dev` do `from-scratch` apaga o PVC `data-postgres-0` e o banco novo nasce com outro `system_identifier`. Em seguida, `SYSID=<identificador antigo> pitr-restore.sh tasks-dev latest` recuperou do arquivo antigo as mesmas tarefas que o banco tinha antes de o volume ser apagado (run 50981595000: 3 tarefas, esperado 3, em 9 s no total; o segundo comando, com um `SYSID` errado, falhou e listou o identificador antigo). O passo espera a primeira base do banco antigo antes de apagar o volume: sem a espera, o volume era apagado menos de um minuto depois do dev subir, o arquivo antigo não tinha base e a recuperação falhava. Nesse run o job `from-scratch` levou 505 s (o passo `pitr no dev`, 109 s), contra 485 s no run 50951000940. Antes da correção, o mesmo passo falhou com `instante inválido: 'latest'` (run 50975167420), porque o script só olhava o identificador do banco em uso. A recuperação do arquivo antigo vale até o último segmento arquivado, e o desligamento limpo do Postgres arquiva o segmento em uso.

No Docker, com o mesmo pod simulado por três contêineres, a mesma recuperação levou 3 s para cada instante e o `walctl.sh` encerrou em 0,28 s ao receber SIGTERM. Essa medida é com ele ocioso.

### CPU, memória e parada do wal-archiver

Throttling do `wal-archiver`: com o limite de 250m, 70% dos períodos de CFS do contêiner estavam estrangulados (33 de 47 em 6 rodadas, 919 ms de CPU, 153 ms por rodada), porque cada rodada abria mais de 20 processos em rajada (`psql` duas vezes, `pg_isready`, `ls`, `du`, `find`, `sed`, `awk`). Medido no Docker, com a imagem do repositório, `--cpus 0.25` e `cpu.stat`: depois de a rodada passar a executar um só `date` e ler o estado de arquivos, 10 rodadas (600 s) deram 5 períodos estrangulados em 29 (17%, 180 ms de CPU, 18 ms por rodada); as rodadas de manutenção, a cada 10, concentram o que sobra. Uma tentativa intermediária que só juntou as duas consultas e cortou processos ainda estrangulava 46% (12 de 26). O limite de CPU dos contêineres não mudou (750m e 250m), nem a quota.

Memória do `wal-archiver`: o limite de 128Mi fica. O pico medido no dev foi 56 MiB em 2 h, com uma base tirada, e no Docker com `--memory 128m` o `memory.peak` ficou em 49,3 MiB com o `pg_basebackup` e o `pg_verifybackup` de uma base de 40 MiB. A soma de `limits.memory` do dev continua em 1.920Mi de 3Gi.

Parada durante o base backup: o `walctl.sh` esperava a rodada terminar para atender ao sinal e, mesmo depois dela, dormia mais 60 s. Um pod apagado nesse intervalo gastava os 30 s de prazo e o contêiner recebia SIGKILL. No e2e do run 51664188677 (tentativa 1), o pod foi apagado 68 s depois de criado, quando sai o primeiro base backup, e o `/ready` levou 38,5 s para voltar; em 10 execuções fora desse intervalo levou de 10,1 a 11,0 s. No Docker, o `wal-archiver` parou em 31,3 s com saída 137 e o Postgres em 4,8 s. Agora o sinal interrompe a rodada: em três execuções, o `wal-archiver` parou em 0,9 a 1,8 s e o Postgres em 2,0 a 3,4 s. A base interrompida fica como `.partial-*`, e o pod seguinte a apaga e tira outra. A base que sai na poda também recebe esse nome antes de ser apagada, para uma parada no meio não deixar uma base incompleta com nome de válida. O `tests/pitr/stop-in-time.sh`, no job `postgres-check`, para os dois contêineres durante o primeiro base backup e exige que saiam sozinhos em até 15 s.

## O que mudou em relação ao Swarm

| Docker Swarm (devops-api-flask) | Kubernetes (aqui) |
| --- | --- |
| `service` com `replicas` | `Deployment` + `Service`; HPA no prod |
| `deploy.labels` do Traefik | `Ingress` com `ingressClassName: traefik` |
| *Overlay network* compartilhada | DNS de `Service` e NetworkPolicies com bloqueio de entrada e saída por padrão |
| `healthcheck` | `livenessProbe` em `/metrics` na porta `metrics` e `readinessProbe` em `/ready` |
| Docker secrets | `Secret` gravado pelo Terraform com senha gerada no apply |
| `docker stack deploy` por SSH | `kubectl apply -k` no dev; sync manual do Argo CD no prod |
| Tarefas em memória | Postgres com volume persistente |
| Tag `latest` | Tag pelo SHA do commit |
| `tasks.<serviço>` no `dns_sd_configs` | `ServiceMonitor` |
| Promtail | Grafana Alloy |

## Problemas encontrados

Coisas que quebraram durante a montagem e como ficaram resolvidas:

| Sintoma | Causa | Solução |
| --- | --- | --- |
| `kubectl` sem resposta logo após criar o cluster no Windows | O kubeconfig apontava para `host.docker.internal`, que resolvia para o IP da rede local | `kubeAPI.host` e `hostIP` em `127.0.0.1`, porta fixa 6550, em `cluster/k3d.yaml` |
| Uma carga no dev derrubou também a entrada do prod | O nginx do `k3d-homelab-serverlb`, que dev e prod dividem, vem com 1.027 `worker_connections` por worker neste cluster e gasta duas por conexão de cliente | `settings.workerConnections=8192` em `cluster/k3d.yaml`, que só vale na criação do cluster; o teste `tests/ingress/worker-connections.sh` cobre no CI |
| `helm install` do Loki falhava com "more than zero replicas configured for both the monolithic and simple scalable targets" | O chart 21.x mantém réplicas padrão em `backend`, `read` e `write` | Zerar as três em `infra/terraform/values/loki.yaml` |
| Painel de req/s por rota vazio | `flask_http_request_total` só tem `method` e `status`; o label de rota está no histograma | Usar `flask_http_request_duration_seconds_count` |
| Volume do Postgres 18 montado no caminho antigo | A partir do 18 o `PGDATA` é `/var/lib/postgresql/18/docker` | Montar o PVC em `/var/lib/postgresql` |
| Sob carga, pods da API reiniciavam no pico e um deles travou em `CreateContainerError` | O `/health` dividia as 4 threads do gunicorn com o tráfego; com timeout de 2 s e 3 falhas, o kubelet matava pods que só estavam saturados | Liveness com `timeoutSeconds: 5` e `failureThreshold: 6` e, depois, em `GET /metrics` na porta `metrics`, que não disputa as threads de requisição ([Liveness na porta de métricas](#liveness-na-porta-de-métricas-em-2112)); a readiness continua tirando o pod do balanceamento |
| Traefik devolvia 502 logo depois de um rollout | O pod antigo recebia SIGTERM e fechava as conexões enquanto o Traefik ainda o tinha como destino | `preStop` com `sleep`, mais tempo de encerramento e keep-alive do gunicorn acima do pool do Traefik ([Rollout sob carga](#rollout-sob-carga)) |
| Cada `kubectl apply` do prod derrubava as réplicas de 4 para 2 | O overlay fixava `replicas: 2` e brigava com o HPA | Sem `replicas` nos manifests; o HPA decide |
| Chart do Loki desatualizado no repositório `grafana` | Desde mar/2026 o chart é mantido em `grafana-community` | Usar `https://grafana-community.github.io/helm-charts` |
| Depois de reiniciar o host ou o cluster, pods ficam parados em `CreateContainerError` com "failed to reserve container name" | No boot, o k3s agent reinicia algumas vezes (`failed to find interface with specified node ip`) enquanto o containerd segue de pé. No log do containerd, o container é criado e iniciado, e 0,5 s depois chega outro pedido com o mesmo nome; a reserva do nome não é liberada nem depois que o container é removido. Em 3 ciclos de `k3d cluster stop/start`, só um voltou sozinho (em 5 min 41 s); nos outros dois, `svclb-traefik`, Loki e Grafana continuavam presos depois de 12 min | Recriar o pod. `scripts/post-reboot.sh` lista os presos e imprime o `kubectl delete pod` de cada um; o alerta `PodStuckCreateContainerError` dispara depois de 10 min, para não pegar o ciclo que se recupera sozinho |
| Painéis de `rate()` vazios no Grafana, com o Prometheus guardando só 1 amostra a cada 5 min | O relógio do Windows estava 2 min 15 s adiantado, e a VM do WSL alternava entre essa hora e a certa. O Prometheus descartava como fora de ordem toda amostra mais antiga que a última gravada, cerca de 500 por segundo | Sincronizar o relógio do Windows. Os descartes pararam uns 2,5 min depois, quando a hora real passou das amostras gravadas adiantadas. O contador `prometheus_target_scrapes_sample_out_of_order_total` mostra o problema |
| `terraform plan` falhava com "no cached repo found" depois de limpar o `%TEMP%` | O SDK do Helm percorre o `repositories.yaml` global do usuário e exige o índice em cache de cada repositório listado, mesmo com `repository` por URL nos `helm_release`: com o cache global vazio, o plano do `policy-controller` falhou procurando `prometheus-community-index.yaml` | `repository_config_path` e `repository_cache` no provider `helm`, em `infra/terraform/.helm/`, ignorada pelo git. Com `HELM_REPOSITORY_CACHE` apontando para uma pasta vazia, o plano passou |
