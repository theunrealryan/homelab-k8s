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
| A 300 req/s, com o HPA começando em 2 réplicas, o p99 passou de 300 ms em 3 de 5 rodadas em 14/12 e em 1 de 5 em 20/12 | Prod no k3d do notebook, k6 no mesmo host, 180 s de carga | A capacidade em outro hardware, nem com dados: a lista tinha 0 tarefas. As rodadas são de antes da liveness em `/metrics`, do buffering e do retry. A diferença entre os dois dias não foi isolada | [HPA sob carga](#hpa-sob-carga) |
| Com 4 réplicas prontas desde o início, o p99 passou de 300 ms em 1 de 5 rodadas, e a mediana do p99 caiu de 351 ms para 234 ms | Comparado só com a série que começa em 2 réplicas no mesmo período, 14/12 e 15/12 | Que a diferença se repita: são cinco rodadas por série, e as faixas se sobrepõem | [4 réplicas desde o início](#cinco-rodadas-com-4-réplicas-desde-o-início) |
| Com a liveness em `GET /metrics`, o pod saturado não reiniciou; com `GET /health`, reiniciou nas 3 rodadas | Dev, 1 réplica com limite de 1 CPU, 300 req/s por 300 s via `port-forward` | Que as falhas diminuam (com `/metrics`, de 14.430 a 39.070 entre rodadas) ou que a sonda perceba todas as threads presas | [Liveness na porta de métricas](#liveness-na-porta-de-métricas-em-2112) |
| Na página de 50, uma réplica da API satura entre 250 e 300 req/s; duas atenderam 500 no mesmo notebook | Contêineres sem Kubernetes nem Traefik, k6 no mesmo host, tabela de 10 mil a 85 mil linhas, 5 repetições | A capacidade do prod, com TLS, Traefik e sondas, nem o ganho de 2 para 4 réplicas | [Capacidade por réplica](#capacidade-por-réplica) |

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

A diferença entre os containers e os pods é do próprio K3s (API server, etcd/kine, kubelet) e do cache de páginas.

A medição por container contra requests e limites, numa janela de 72 horas, está em [Capacidade](capacidade.md).

## Rollout sob carga

k6 rodando nativo no host (fora do Docker), 50 req/s constantes em `GET /tasks` por 75 s, com um `kubectl rollout restart` no meio de cada rodada, 1 réplica no dev. O script dessas rodadas saiu do repositório: hoje o `tests/resilience/rollout.sh` troca a imagem sob carga em todo e2e e falha com qualquer resposta fora de 2xx ([Upgrade e queda do banco no e2e](#upgrade-e-queda-do-banco-no-e2e)).

| Configuração da API | Rodadas | Requisições | Respostas fora de 2xx |
| --- | --- | --- | --- |
| Sem `preStop` | 3 | 11.252 | 989 (53, 458 e 478) |
| `preStop` de 10 s, `terminationGracePeriodSeconds: 40` e `--keep-alive 95` no gunicorn | 3 | 11.252 | 0 |

O k6 não descartou nenhuma iteração. As rodadas são de 07/12/2026, por HTTP na porta 8080, antes do TLS, e a saída bruta do k6 não está no repositório. A configuração sem `preStop` é a anterior ao commit `963cd8c`.

## Upgrade e queda do banco no e2e

`tests/resilience/` roda no job `e2e` do CI, depois do smoke, contra o dev com 1 réplica. O k6 (`traffic.js`) faz 20 iterações por segundo de `POST`, `GET`, `PUT` e `DELETE` em `/tasks` pelo Traefik. Conta como falha qualquer resposta fora de 2xx, qualquer timeout e qualquer iteração descartada; na queda do banco, o 503 e a iteração descartada deixam de contar.

Upgrade (`rollout.sh`): com o k6 ligado, o script troca a imagem do overlay pela do build com `kubectl apply -k`. O rollout usa `maxSurge: 1` e `maxUnavailable: 0`. O k6 sobe com teto de 120 s, e o script o encerra 5 s depois de o pod antigo sair.

| Configuração | Runs | Requisições | Fora de 2xx |
| --- | --- | --- | --- |
| Com `preStop`, carga fixa de 90 s na primeira e de 50 s nas outras | 50944992599, 50946259560, 50947777064 e 50948645207 | 19.216 | 0 |
| Sem `preStop` (controle negativo) | 50947089309 | 3.976 | 37: 11 respostas 502 e 26 timeouts de 5 s |
| Sem `preStop`, repetido com a carga até o fim do rollout | 50955854484 | 1.770 | 36: 11 respostas 502 e 25 timeouts |

Na run 50947777064 a imagem promovida tinha só a migration 0001 e o build tinha a 0002, que o `initContainer` do pod novo aplica enquanto o antigo atende.

O pod antigo saiu de 27 a 29 s depois do começo da carga. Numa runner lenta saiu aos 46 s, também sem falha no k6, e a run 50952466725 foi reprovada porque a carga de então era fixa em 50 s.

Queda do banco (`postgres-outage.sh`): com 5 iterações por segundo, o script cria 5 tarefas, apaga o pod `postgres-0` e consulta o `/ready` a cada 0,5 s. Exige que o `/ready` saia de 200 (senão a queda não foi observada), que volte a 200 em 3 consultas seguidas em até 25 s, que nenhuma resposta seja diferente de 2xx e 503, que o nome, o UID e o `restartCount` dos pods da API não mudem, que o UID do `postgres-0` mude e que as 5 tarefas continuem com o mesmo título.

O limite de 25 s fica acima do pior tempo medido (14,8 s) e abaixo dos 30 s de `terminationGracePeriodSeconds`: se o Postgres for morto por não parar a tempo, o teste reprova a recuperação.

Com as esperas antigas do pool, em cinco runs (50944992599, 50946259560, 50947777064, 50948645207 e 50949464424), o `/ready` voltou a 200 de 6,9 a 14,8 s depois do `kubectl delete pod`, sem resposta 500. A latência máxima foi de 6,04 a 12,83 s nas quatro runs em que foi medida; na primeira, o cliente desistia em 5 s e 30 de 4.498 requisições ficaram sem resposta. As 4 threads do gunicorn esperavam até 5 s por uma conexão, e as requisições seguintes ficavam na fila. A próxima seção mostra o resultado depois de reduzir essas esperas.

## Falha rápida sem banco

Os quatro limites que fazem a API responder sem banco em cerca de 1 s estão na [ADR 0002](adr/0002-postgres-em-statefulset-sem-operador.md#consequências). Antes, o pool esperava 5 s por uma conexão e tentava reconectar por 300 s, e a conexão não tinha limite de tempo.

No `pytest` do job `app`, um teste fecha por 8 s um proxy TCP na frente do Postgres, e outro desconecta o Postgres da rede do Docker, o que some com o par sem RST:

| Medida | Antes | Depois |
| --- | --- | --- |
| `GET /tasks` com o banco fora até o 503 | 5,01 e 5,04 s (run 50954895790) | 1,03 s em 3 execuções locais em container Linux; o teste exige menos de 2 s e passa no CI |
| `check()` volta a `True` depois de o banco voltar | 6,49 s (run 50954895790); 5,9 a 7,7 s em 4 execuções locais em container Linux | menos de 3 s, limite do teste, que passa no CI |
| Chamada numa conexão cujo par sumiu sem RST | presa depois dos 8 s do limite do teste, nas duas execuções da run 50954895790 | 5,06 s (run 50957342006) |
| Conexão a um destino mudo com `PGCONNECT_TIMEOUT=30` | 30,0 s | 2,0 s |

Com a API antiga, o teste de volta a `True` falhou em cinco de seis execuções, porque o resultado depende do momento em que cai a tentativa do backoff.

No e2e (`postgres-outage.sh`, 5 iterações por segundo, `kubectl delete pod postgres-0`), o script exige o `/ready` em 200 até 6 s depois de o novo `postgres-0` ficar Ready e reprova latência máxima de 5 s ou mais:

| API | Runs | `/ready` em 200 depois do `postgres-0` Ready | `/ready` em 200 depois de apagar o pod | 503 | Latência p95 / máxima | 500 e reinícios |
| --- | --- | --- | --- | --- | --- | --- |
| Antes | 50955713675 | 7,18 s (acima do limite de 6 s) | 13,83 s | 8 de 496 | 6,61 s / 11,92 s | 0 e 0 |
| Depois | 50956451900, 50957342006, 50958083052 e 50958946129 (duas execuções) | 1,45 a 3,52 s | 9,47 a 10,90 s | 30 ou 31, de 330 a 510 | 2,16 a 2,78 s / 3,93 a 4,09 s | 0 e 0 |

Com o pod fora do Service, a única requisição que chega ao pool é a da readiness, de 5 em 5 s, e o tempo de volta cabe nesse período. Os 503 passaram de 8 para 30 ou 31: cada um sai em cerca de 1 s em vez de esperar na fila, e a API segue no Service até a readiness falhar 3 vezes seguidas.

## Perda de um nó

`tests/node-loss/run.sh` roda no workflow `drills`, agendado para o dia 1 de cada mês, e em PR que mexa no ensaio, na versão do K3s, no Traefik ou no retry. Num ambiente criado pelo `bootstrap.sh`, ele mata um agente por vez com `docker kill`, com 8 `GET` e 2 `POST` por segundo no prod, por HTTPS e com uma conexão nova por requisição. O nó fica fora até os pods dele serem despejados e volta com `docker start`.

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

No caso da API, o `dialTimeout` sozinho não muda quanto falha, cerca de metade das requisições ([próxima tabela](#com-o-retry-na-api)). Muda a resposta, que passa de um timeout de 5 s no cliente para um 504 do Traefik. O caso do Postgres ficou igual, com o tráfego de 13 a 34 s depois de o nó voltar.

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

O terceiro run parou na troca do PVC de dumps: o ensaio apagava o `postgres-backups` sem olhar o nó, e ele estava num nó saudável, preso pelo pod concluído do último backup. O ensaio passou a seguir a condição do runbook: só apaga se ele era do nó morto.

### O que o ensaio exige

O ensaio reprova se os pods do nó morto não forem despejados, se o prod não responder com o nó fora nos casos do Traefik e da API, se algo não voltar com o nó, se uma escrita confirmada sumir ou for gravada duas vezes, se mais de 25% das requisições falharem nos 40 s depois da morte do nó da API, se o restore não trouxer exatamente o dump, se o `prod-preflight.sh` recusar o prod restaurado ou se, sem o nó, faltar algo que não dependia do disco dele. As durações são só relatadas.

## HPA sob carga

`loadtest/hpa.js`: k6 nativo no host, 30 s de aquecimento a 10 req/s e depois 300 req/s constantes em `GET /tasks` por 180 s, no prod (HPA de 2 a 4 réplicas). Os limites do script reprovam a rodada com p99 acima de 300 ms ou mais de 0,5% de falhas na fase de carga, ou com qualquer iteração descartada na rodada inteira. O limite das iterações descartadas entrou depois das rodadas desta seção, e as tabelas trazem todas elas, inclusive as que algum limite reprova. O k6 e o cluster dividem o mesmo notebook, e por isso as rodadas variam.

Latência, em séries de cinco rodadas, com os valores na ordem delas:

| Série | p99 no k6 | Mediana do p99 | Acima de 300 ms | Erros no k6 | Iterações descartadas | Réplicas 3 e 4 prontas depois do degrau |
| --- | --- | --- | --- | --- | --- | --- |
| [14/12, HPA a partir de 2](#cinco-rodadas-com-o-liveness-atual) | 794 ms, 112 ms, 7,7 s, 351 ms e 62 ms | 351 ms | 3 de 5 | 70, na rodada 3 | 175, 0, 2.552, 53 e 0 | 36 a 91 s |
| [14/12 a 15/12, 4 réplicas prontas](#cinco-rodadas-com-4-réplicas-desde-o-início) | 615, 234, 115, 247 e 51 ms | 234 ms | 1 de 5 | 0 | 191, 36, 0, 26 e 0 | já estavam prontas |
| [20/12, HPA a partir de 2](#cinco-rodadas-em-2012-com-a-verificação-de-imagem) | 2,17 s, 49,1, 52,2, 46,6 e 43,2 ms | 49,1 ms | 1 de 5 | 0 | 779, 0, 0, 0 e 0 | 31 a 60 s |

A mediana de 14/12 ficou acima da meta de 300 ms, e a decisão de manter a meta está na [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md). Só as duas primeiras séries se comparam, porque rodaram uma depois da outra. Entre 14/12 e 20/12 mudaram a imagem da API e o estado do host, e as causas da diferença não foram separadas.

Restart por saturação, em três rodadas por configuração de liveness, ainda em `GET /health` e por HTTP:

| Liveness | p99 no k6 | Fora de 2xx | Iterações descartadas | Restarts |
| --- | --- | --- | --- | --- |
| Timeout 5 s, 6 falhas | 147 ms, 3,2 s e 84 ms | 0 | 0, 949 e 0 | 0 |
| Timeout 2 s, 3 falhas | 895 ms, 11,5 s e 566 ms | 12.951 (27%), na rodada 2 | 339, 6.050 e 96 | 6, na rodada 2 |

Na rodada 2 do liveness de 2 s, o kubelet matou pods que só estavam lentos, e a capacidade caiu no pico. A rodada 2 do liveness de 5 s não reiniciou pod, mas ficou fora da meta de latência. Três rodadas mostram que esse restart acontece, sem dizer com que frequência. O p95 medido dentro da aplicação ficou de 7 a 183 ms: o resto da latência passa fora do Flask, no próprio k6, na rede, no Traefik ou na fila do gunicorn. A sonda de hoje é `GET /metrics` ([Liveness na porta de métricas](#liveness-na-porta-de-métricas-em-2112)).

### Cinco rodadas com o liveness atual

Liveness de 5 s e 6 falhas em `GET /health`, a sonda daquele dia, em 14/12/2026, por HTTPS na 8443. Cada rodada começou 30 s depois de o HPA voltar a 2 réplicas prontas, e nenhuma teve restart.

Os 70 erros da rodada 3 foram 41 timeouts de 10 s do k6 e 29 conexões fechadas (EOF). No Traefik, nenhuma rodada teve resposta 5xx; na rodada 3 apareceu o código 499, de cliente que desistiu. O `TasksApiLatencyBudgetBurnSlow` disparou às 19:38:30 UTC e chegou ao sink. Foi queima planejada, como prevê a [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md).

### Cinco rodadas com 4 réplicas desde o início

Para separar a subida das réplicas 3 e 4 do resto, as cinco rodadas foram repetidas com o HPA do prod em `minReplicas: 4`, aplicado com `kubectl patch` às 20:50:56 UTC de 14/12/2026 e revertido às 00:30:29 UTC de 15/12. Foi uma janela planejada: o Application ficou `OutOfSync`, e o `ArgoAppOutOfSync` disparou às 21:52 e resolveu às 00:32.

O p99 passou de 300 ms em uma rodada de cinco, contra três na série anterior, e a mediana caiu de 351 ms para 234 ms, sem erro nem restart. As faixas se sobrepõem (51 a 615 ms contra 62 ms a 7,7 s), e cinco rodadas por série não separam as duas configurações com folga. Com as réplicas prontas a variação continuou: na rodada 1, o p99 de 1 min chegou a 1,1 s no Traefik e a 135 ms na aplicação.

### Cinco rodadas em 20/12 com a verificação de imagem

Em 20/12/2026, das 12:56 às 13:39 UTC, as cinco rodadas foram repetidas com o mesmo procedimento de 14/12, agora com a verificação de imagem na admissão do `tasks-prod`. O [painel do Grafana](img/grafana-carga-2026-12-20.png) mostra as cinco, com a latência medida na aplicação.

Só a rodada 1 passou de 300 ms. Nela, uma das duas réplicas novas foi para um nó sem a imagem e a baixou em 10 s; as duas ficaram prontas em 58 e 56 s, na faixa das rodadas 2 e 3 (50 a 60 s). O `TasksApiLatencyBudgetBurnFast` (`critical`) disparou às 13:00:29 UTC e resolveu às 13:07:59, também como queima planejada. As rodadas 2 a 5 não geraram alerta de SLO.

#### Fases do scale-up

Medido em 20/12/2026 com o mesmo `loadtest/hpa.js`, o HPA começando em 2 réplicas e a verificação de imagem na admissão, em dois conjuntos: três rodadas (seis réplicas novas) e as cinco da seção acima (dez). Os horários do Kubernetes têm resolução de 1 s.

| Fase | 3 rodadas, mín a máx (s) | 5 rodadas, mín a máx (s) |
|---|---|---|
| Degrau de 300 req/s até o `SuccessfulRescale` do HPA | 11 a 26 | 15 a 39 |
| `SuccessfulRescale` até `PodScheduled` | 9 a 18 | 10 a 18 |
| `PodScheduled` até `Initialized` (imagem e `initContainer` `migrate`) | 3 a 10 | 2 a 13 |
| `Initialized` até `Ready` | 2 a 6 | 2 a 8 |
| Degrau até `Ready` | 29 a 47 | 31 a 60 |

A detecção do HPA foi a maior fase em 9 das 10 réplicas das cinco rodadas, e a admissão (do `SuccessfulRescale` ao `PodScheduled`) foi a segunda em 8. Nas três rodadas, o p99 do k6 ficou entre 59 e 94 ms, sem falha, e uma delas descartou 2 iterações.

A admissão passa pelo `policy.sigstore.dev`, o webhook da verificação de imagem ([ADR 0010](adr/0010-verificacao-de-imagem-no-prod.md)), cuja validação levou em média de 5,1 a 5,7 s, conforme a rodada. Cada rodada passa por uma validação do ReplicaSet e por uma de cada pod, em série: a espera foi de 10 a 12 s na réplica 3 e de 16 a 18 s na réplica 4, de 20% a 44% do tempo até `Ready`.

#### Por que a mesma imagem é verificada duas vezes

Lido em 20/12/2026 no código da v0.15.1 do policy-controller: o resultado da validação tem uma interface de cache, mas `FromContext` (`pkg/webhook/cache.go`) devolve o `NoCache` quando o contexto não traz um cache, e nenhum código do repositório chama `webhook.ToContext`. Cada validação refaz o caminho do atestado. `validatePodSpec` verifica `initContainers` e depois `containers`, uma lista de cada vez, e por isso o `migrate` e o `api`, com a mesma imagem, pagam a validação inteira duas vezes em série, a 2,5 a 3,1 s uma da outra no log do webhook. A leitura não separou quanto disso vai para a rede até o `ghcr.io` e quanto para a verificação do bundle.

### Uma rodada de 300 s em 20/12, sem controle

Em 20/12/2026, das 22:35:22 às 22:40:54 UTC, o `hpa.js` rodou uma vez no prod com 300 s de carga em vez de 180 s, com o navegador e o Grafana abertos no mesmo notebook. Foram 83.242 requisições (251,5/s), 8,18% de falhas, 7.059 iterações descartadas, p99 de 10 s (o timeout do k6) e 1 restart, com 4 réplicas. Os números são da rodada inteira, com o aquecimento.

O restart foi da sonda de liveness: uma réplica nova falhou no `/health` seis vezes seguidas, com 57 MB de memória e limite de 384 MB. As réplicas disponíveis chegaram a 1 durante a rodada. A duração maior e o estado do host mudaram juntos, e a causa da saturação não foi separada.

O `TasksApiLatencyBudgetBurnFast` disparou às 22:38:59 UTC, o `TasksApiAvailabilityBudgetBurnFast` às 22:41:29 e o `TasksApiLatencyBudgetBurnSlow` às 22:54:29. Foi queima planejada, como prevê a [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md).

### Liveness na porta de métricas, em 21/12

Em 21/12/2026 a sonda foi medida no dev (1 réplica, limite de 1 CPU por container), com o `hpa.js` em 300 req/s por 300 s, aquecimento incluído, por `kubectl port-forward` e com até 1.500 VUs. O pod ficou em 997m de CPU. As duas sondas têm período de 10 s, timeout de 5 s e 6 falhas, e cada uma teve três rodadas:

| Liveness | Requisições | Falhas | Iterações descartadas | p99 da fase de carga | Restarts | Falhas de Liveness | Falhas de Readiness |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `GET /health` na porta `http` | 51.141, 52.020 e 49.232 | 38.287, 37.966 e 38.931 | 39.161, 38.282 e 41.069 | 10,0, 10,0 e 10,1 s | 1 em cada | 6 em cada | 18, 19 e 18 |
| `GET /metrics` na porta `metrics` | 60.383, 64.797 e 61.082 | 39.070, 14.430 e 24.231 | 29.919, 25.504 e 29.219 | 11,2, 10,0 e 10,8 s | 0 | 0 | 66, 62 e 63 |

Com `/metrics`, a readiness deixou o pod fora do Service durante a maior parte de cada rodada. A variação das falhas entre rodadas é maior que a diferença entre as médias, então a comparação só separa o restart. Durante a primeira rodada com `/metrics`, 1 leitura do `/ready` do prod deu código 000, e a causa não foi investigada.

Três rodadas anteriores, pelo Traefik e com `/health`, não reproduziram o restart: com o k6 limitado a 250 VUs para não esgotar o load balancer que o dev divide com o prod ([Problemas encontrados](#problemas-encontrados)), a fila na API ficou em torno de 1,3 s, abaixo do timeout da sonda. Foram 0 falhas, p99 de 1,37, 1,53 e 1,34 s e 25.990, 27.186 e 26.352 iterações descartadas.

Para ver se a sonda nova ainda reinicia um pod travado, o worker do gunicorn foi congelado com `SIGSTOP`. Congelado uma vez, o master o trocou em 31,5 s, sem restart. Com todo worker novo congelado também, o kubelet reiniciou o container 86 s depois do primeiro congelamento, com 6 falhas de Liveness; a diferença para os 60 s do `failureThreshold` não foi isolada.

A sonda nova não percebe as quatro threads de requisição presas com o processo vivo ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md#atualização-de-2026-12-21-liveness-na-porta-de-métricas)), e o `timeout` do gunicorn também não, porque o worker `gthread` o renova na thread principal. Pelo código, nesse caso a readiness tira o pod do Service. O `TasksApiNoReplicasAvailable` só dispara com menos de 1 réplica disponível por 2 min, e os alertas de queima dependem do que o Traefik vê. O `TasksApiTargetDown` não dispara, porque a porta `metrics` continua respondendo. O que impede uma thread de ficar presa no banco são o `statement_timeout` de 5 s e os limites de [Falha rápida sem banco](#falha-rápida-sem-banco).

## Capacidade por réplica

Medida em 26/12/2026 com o `loadtest/capacity.sh`: Postgres e API em contêineres no Docker Desktop, sem Kubernetes, com as imagens, os argumentos do gunicorn e o limite de 384 MiB do prod. Não há Traefik, TLS, sondas nem coleta de métricas no caminho. O k6 roda no mesmo notebook, com até 100 VUs e conexões reaproveitadas. A tabela começa com 10 mil linhas e títulos de 60 caracteres, e cada degrau dura 60 s. A segunda série abaixo sai deste comando, em uns 55 min; o `GUARD_URL` aborta a rodada se o endereço deixar de responder 200:

```bash
GUARD_URL=https://tasks.localhost:8443/ready bash loadtest/capacity.sh <PASTA> 5 \
  1/page/250 2/page/300 1cpu/page/200 1/page/300 2/page/400 1/create/250 1cpu/page/300 2/page/500
```

A primeira série usou uma réplica sem limite de CPU, com três repetições por degrau, com a ordem das operações trocada a cada uma e a taxa sempre subindo. Ela rodou com uma versão anterior do script, com as mesmas imagens, os mesmos limites e a mesma carga:

| Operação | p99 a 200 req/s | p99 a 250 req/s | Concluídas por segundo, pedindo 300 | Descartadas a 300 |
| --- | --- | --- | --- | --- |
| `GET /tasks` sem nenhuma tarefa a devolver | 12 a 17 ms | 28 a 115 ms | 299 a 300 | 0 a 0,4% |
| `GET /tasks`, página de 50 | 13 a 17 ms | 32 a 77 ms | 283 a 287 | 4,2 a 5,8% |
| `POST /tasks` | 50 a 51 ms | 62 a 440 ms | 267 a 288 | 4,0 a 11,0% |

Nenhuma requisição falhou. De 100 a 200 req/s, cada uma custou de 2,2 a 2,8 ms de CPU da API nas três operações: a página cheia custa quase o mesmo que a vazia. A página de 100 só foi medida a 100 req/s, com 2,6 ms.

Para saber se o teto é da réplica ou do notebook, a segunda série comparou uma e duas réplicas na página de 50. São cinco repetições, com a ordem dos passos girando; a tabela traz a mediana e, entre parênteses, a faixa quando ela varia. No mesmo comando, o `POST` a 250 req/s concluiu todas as requisições nas cinco vezes, com p99 de 73 ms (63 a 278):

| Réplicas | Pedido | Concluídas por segundo | Descartadas | p99 | CPU da API |
| --- | --- | --- | --- | --- | --- |
| 1 | 250 req/s | 250 | 0 | 38 ms (34 a 238) | 0,61 (0,61 a 0,86) |
| 1 | 300 req/s | 288 (256 a 290) | 3,8% (3,2 a 14,6) | na fila | 1,33 |
| 1, limite de 1 CPU | 200 req/s | 200 | 0 | 11 ms (10 a 28) | 0,46 |
| 1, limite de 1 CPU | 300 req/s | 230 (226 a 231) | 23,3% (22,9 a 24,5) | na fila | 1,01 |
| 2 | 300 req/s | 300 | 0 | 14 ms (11 a 28) | 0,79 (0,77 a 0,84) |
| 2 | 400 req/s | 400 (390 a 400) | 0 (0 a 2,5%) | 31 ms (25 a 390) | 1,16 (1,15 a 1,70) |
| 2 | 500 req/s | 500 | 0 (0 a 0,1%) | 136 ms (85 a 181) | 1,80 (1,71 a 1,94) |

Na página de 50, uma réplica satura entre 250 e 300 req/s, e perto de 230 com o limite de 1 CPU do dev. Duas atenderam 500 no mesmo notebook, então o teto a 300 é da réplica. A CPU está em núcleos lógicos, dos 8 do Docker Desktop, e a do Postgres não passou de 0,4. O p99 dos passos com fila fica de fora porque quem o define são os 100 VUs. Os piores valores de quatro passos vêm da terceira repetição, em parte da qual houve consultas de leitura ao cluster no mesmo host; ela ficou na conta.

O HPA do prod mira 70m de CPU por pod ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)). Pelo custo medido, isso é perto de 28 req/s por réplica, cerca de um décimo do teto medido aqui.

Estes números não dizem a capacidade do prod. No cluster, a 300 req/s e com pelo menos 2 réplicas, o p99 passou de 300 ms em parte das rodadas ([HPA sob carga](#hpa-sob-carga)), e a causa não foi isolada. Em duas delas o log do load balancer do k3d registra `worker_connections are not enough` na entrada do prod: 29 vezes na rodada 3 de 14/12, o mesmo número de conexões fechadas que o k6 viu, e 281 na de 300 s de 20/12. Já havia fila, porque só com ela o k6 abre tantas conexões; o efeito do limite no p99 não foi medido. O cluster no ar ainda tem o limite de 1.027 por worker ([Problemas encontrados](#problemas-encontrados)).

## Alertas de SLO no cluster

As regras e os limiares estão em [SLOs](observabilidade.md#slos). As duas quedas abaixo são de 14/12/2026, com a API do prod escalada a zero e 20 req/s: queima planejada, como prevê a [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md). Uma tentativa anterior, com as métricas de service do Traefik, não disparou nada.

Na primeira queda, às 11:25:34 UTC, o `TasksApiAvailabilityBudgetBurnFast` chegou ao sink 177 s depois. A série de router do Traefik tinha sido criada 3,6 min antes, então todas as janelas, de 5 min a 1 dia, viam a mesma história curta, e esse número não mede a detecção numa série estável. O alerta resolveu 29,5 min depois da volta da API, quando a queda saiu da janela de 30 min.

A segunda queda veio depois de 1 h a 20 req/s (71.981 requisições na janela de 1 h):

| Evento | Horário (UTC) | Desde o início |
| --- | --- | --- |
| API escalada a zero; o Traefik passa a responder 503 | 14:54:05 | 0 |
| `TasksApiAvailabilityBudgetBurnFast` em `pending` | 14:55:30 | 1 min 25 s |
| `...BurnFast` em `firing` | 14:57:30 | 3 min 25 s |
| `TasksApiNoReplicasAvailable` (`critical`) no sink | 14:57:34 | 3 min 29 s |
| `...BurnFast` no sink | 14:58:29 | 4 min 24 s |
| API de volta com 2 réplicas | 14:58:59 | 4 min 54 s |
| `...BurnSlow` ativo e calado pelo `...BurnFast` no Alertmanager (`suppressed`, nada no sink) | 15:10:29 | 16 min 24 s |
| `...BurnFast` resolvido (`endsAt`) | 15:28:29 | 29,5 min depois da volta da API |
| `...BurnSlow` chega ao sink, sem o `critical` para calar | 15:31:28 | |
| `...BurnFast` chega ao sink como `resolved` | 15:33:28 | preso no `group_interval` de 5 min |

Quem disparou foi o par de 6 h: a primeira queda ainda estava na janela de 6 h (razão de 5,6% às 14:55:30), e a de 30 min passou de 3% em 1,5 min. O par de 1 h chegou a 6,8% às 14:58:30, abaixo dos 7,2%, quando a API voltou. Então 4 min 24 s é o tempo para uma segunda queda dentro de 6 h. O k6 contou 108.301 requisições, 5.745 delas fora de 2xx, todas na janela da queda.

### A mesma rodada no k6 e no Prometheus

Uma rodada só do `loadtest/hpa.js` no prod em 14/12/2026, 300 req/s por 180 s: 0 erros e p99 de 299 ms no k6, com 46 iterações descartadas. No Prometheus, a janela de 5 min chegou a 3,15% de requisições acima de 300 ms; a de 1 h, com 54.488 requisições, ficou em 0,74%, dentro do orçamento de 1%. Nenhum alerta de SLO disparou. As [cinco rodadas seguintes](#cinco-rodadas-com-o-liveness-atual) não confirmaram a folga: o p99 variou de 62 ms a 7,7 s, e o alerta lento de latência disparou.

Os 3,15% são o maior valor de uma janela deslizante no servidor, e o p99 do k6 é do cliente e cobre os 180 s. A regra lê o bucket de 300 ms sem interpolar, então a interpolação não entra na diferença. O efeito da janela aparece na rodada 1 de [20/12](#cinco-rodadas-em-2012-com-a-verificação-de-imagem): a janela de 5 min chegou a 19,5% quando só continha o começo da rodada e ficou em 7,56% quando passou a conter a rodada toda. A diferença de 14/12 não foi isolada: as séries daquele dia já saíram da retenção de 3 dias, e não dá para dizer quais requisições compuseram os 3,15%.

### Teste dos seletores

O `tests/signals/run.sh` ([o que ele confere](observabilidade.md#seletores-contra-séries-reais)), em 22/12/2026 (UTC), no `bootstrap` do PR que o adicionou e num Prometheus local:

| Execução | Resultado |
| --- | --- |
| Primeira ([run 50939596198](https://github.com/theunrealryan/homelab-k8s/actions/runs/50939596198)) | 50 consultas viraram 81 seletores no Prometheus e 2 no Loki. Falhou depois dos 100 s de espera, só por três séries do kube-state-metrics que ainda não estavam nas exceções; nenhuma regra ou painel estava quebrado |
| Com as 9 exceções ([run 50940940638](https://github.com/theunrealryan/homelab-k8s/actions/runs/50940940638) e [50942473842](https://github.com/theunrealryan/homelab-k8s/actions/runs/50942473842)) | Passou em 26 s e em 62 s, com o job `from-scratch` em 5 min 47 s e 6 min 42 s |
| Três quebras de propósito num branch descartável ([run 50941028327](https://github.com/theunrealryan/homelab-k8s/actions/runs/50941028327)): um valor de `service`, um nome de label e um nome de métrica errados | Falhou com seis linhas, cada uma com arquivo, painel ou regra e seletor, como `o matcher deploy="tasks-api" não acha série (nenhuma série tem o label deploy)` |
| Consulta de série forçada a achar tudo, num Prometheus descartável | As sete exceções de evento registraram `com série`. Só falharam as duas estruturais daquela versão (a do HPA e a da cópia do backup, hoje de evento) e uma exceção de teste sem seletor |

## Arquivamento de WAL e recuperação no dev

A decisão e os valores escolhidos estão na [ADR 0020](adr/0020-arquivamento-de-wal-e-pitr-no-dev.md), e os passos no [runbook](runbooks/backup.md#recuperar-o-dev-para-um-instante-pitr).

### RPO e tamanho dos segmentos

O `archive_timeout=60` fecha um segmento 60 s depois da última troca, se houve atividade. O que ainda não saiu do `pg_wal` para o arquivo é, no máximo, o que foi gravado nos últimos 60 s mais o tempo de comprimir e gravar o segmento: o RPO é de 61 s, para quem perde o volume de dados e mantém o arquivo. Medido no CI (run 50951000940), sem forçar a troca: 55,2 s entre o commit e o segmento arquivado.

O custo de encurtar é o segmento forçado, que tem 16 MiB mesmo quase vazio. Medido com a imagem do repositório: um segmento de 16 MiB de zeros vira 16.303 bytes com `gzip` no nível padrão, e os segmentos quase vazios do teste ficaram em 16,4 a 22,6 KB. Com atividade em todo minuto, são 1.440 segmentos por dia, 22,7 MiB. Com 10 s seriam 8.640 e 136 MiB por dia.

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

A conta usa a base de 47 MiB, 22,7 MiB de segmentos forçados por dia e 61 bytes por linha. O orçamento de 1.536 MiB (`ARCHIVE_CAPACITY_MB`, 75% do PVC) vale para esse tamanho de banco. As bases crescem com os dados. Num Postgres 18.7 descartável, 1 milhão de linhas com título de até 14 caracteres ocupou 87 MiB (65 da tabela e 22 do índice), e a base física foi a 134 MiB; com título de 60 caracteres, as linhas ocuparam 133 MiB. Pela conta, gravando 1 milhão de linhas curtas por dia, por volta do 7º dia o `walctl.sh` já descarta a base mais velha antes de tirar a nova e registra `ERRO`. O teto físico é maior: um segmento cheio e incompressível a cada minuto seria 22,5 GiB por dia, a partir de 273 KiB/s sustentados, e nenhum PVC de 2 Gi aguenta isso por capacidade.

No Docker, com o orçamento de 1.536 MiB e 3 bases de 47 MiB, o `walctl.sh` manteve as 2 mais novas e apagou os segmentos anteriores ao inicial da mais antiga. Com 2 bases e orçamento de 40 MiB, derrubou o arquivo para 1 base e registrou o `ERRO`. Ele mede o arquivo a cada 10 min, e a folga de 512 MiB até o tamanho do PVC cobre nesse intervalo até 0,85 MiB/s de WAL comprimido.

### Soma da quota do dev

Somando o `wal-archiver` (requests 20m e 64Mi, limits 250m e 128Mi), o limite de CPU do contêiner `postgres` fixado em 750m (requests e limite de memória como na base) e o pod `postgres-pitr` (requests 100m e 128Mi, limits 500m e 512Mi), com o Postgres, a API e o job de backup no ar ao mesmo tempo:

| Recurso | Uso | Quota |
| --- | --- | --- |
| `requests.cpu` | 320m | 1 |
| `requests.memory` | 512Mi | 1Gi |
| `limits.cpu` | 3,5 | 4 |
| `limits.memory` | 1.920Mi | 3Gi |
| `pods` | 4 | 8 |

O `limits.cpu` é o que aperta. O pior caso, um rollout da API com o job de backup no ar, soma API 1 + API nova 1 + Postgres 0,75 + arquivador 0,25 + backup 1 = 4,0 de 4. Sem o limite de 750m no `postgres`, a mesma conta dava 4,25.

### Recuperação no from-scratch

Medido no run 50951000940, job `from-scratch`: 3 tarefas, 5 criadas (8), instante do banco registrado, 55,2 s de espera pelo arquivamento natural, `DELETE` (3), um commit e `pg_switch_wal()`. A recuperação até o instante anterior ao `DELETE` mostrou 8 tarefas e a posterior mostrou 3, as duas em 4 s (do `kubectl apply` do pod até ele ficar pronto), com `failed_count` do `pg_stat_archiver` em 0 antes e depois. O passo levou 100 s.

Volume de dados perdido: o `from-scratch` apaga o PVC `data-postgres-0`, e o banco novo nasce com outro `system_identifier`. Em seguida, `SYSID=<identificador antigo> pitr-restore.sh tasks-dev latest` recuperou do arquivo antigo as mesmas 3 tarefas que o banco tinha antes, em 9 s (run 50981595000). Com um `SYSID` errado, o comando falhou e listou o identificador antigo. O passo espera a primeira base do banco antigo antes de apagar o volume: sem base no arquivo, a recuperação falha. A recuperação vale até o último segmento arquivado. O desligamento limpo do Postgres arquiva o segmento em uso, e foi esse o caso medido.

### CPU, memória e parada do wal-archiver

Throttling do `wal-archiver`, medido no Docker com `--cpus 0.25` e `cpu.stat`: com mais de 20 processos por rodada, 70% dos períodos de CFS estavam estrangulados (33 de 47, 153 ms de CPU por rodada). Depois de a rodada passar a executar um só `date` e ler o estado de arquivos, foram 5 de 29 (17%, 18 ms por rodada). O limite de 250m não mudou.

Memória do `wal-archiver`: o limite de 128Mi fica. O pico medido no dev foi 56 MiB em 2 h, com uma base tirada, e no Docker com `--memory 128m` o `memory.peak` ficou em 49,3 MiB com o `pg_basebackup` e o `pg_verifybackup` de uma base de 40 MiB.

Parada durante o base backup: antes, o `walctl.sh` esperava a rodada terminar para atender ao sinal, e um pod apagado nesse intervalo gastava os 30 s de prazo até o SIGKILL. No e2e do run 51664188677 (tentativa 1), isso levou o `/ready` a 38,5 s para voltar; em 10 execuções fora desse intervalo levou de 10,1 a 11,0 s. Com o sinal interrompendo a rodada, em três execuções no Docker o `wal-archiver` parou em 0,9 a 1,8 s, contra 31,3 s antes, e o Postgres em 2,0 a 3,4 s. O `tests/pitr/stop-in-time.sh`, no job `postgres-check`, exige que os dois saiam sozinhos em até 15 s.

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
