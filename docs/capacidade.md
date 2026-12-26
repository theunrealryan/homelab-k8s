# Capacidade: requests contra uso

[Voltar ao README](../README.md)

A plataforma pesa muito mais que a aplicação: ficou com 91% da memória em uso nas 72 horas medidas. O total, 2.650 MiB na mediana e 138m de CPU na média, ocupa uma fração pequena de um nó de 8 vCPUs e 15.994 MiB. O Argo CD e o cert-manager não tinham request de memória e agora [declaram 464 MiB](#requests-de-memória-do-argo-cd-e-do-cert-manager), e o Prometheus e o `alert-sink`, que passavam do que pediam, [pedem 272 MiB a mais](#requests-de-memória-do-prometheus-e-do-alert-sink). O [modelo de custo](#modelo-de-custo) converte esses números em nós, disco e rateio por namespace, com o preço informado por quem lê. No notebook o que se paga é a energia; numa nuvem, só os nós e o disco ficariam de 347 a 4.397 unidades monetárias por mês com os preços de exemplo, e control plane, balanceador e tráfego entram por fora.

## Condições e janela

| Item | Valor |
| --- | --- |
| Cluster | k3d com 1 server e 2 agents, K3s v1.35.5, no Docker Desktop (WSL2) |
| Capacidade | 8 vCPUs e 15.994 MiB, iguais nos três nós porque são os do host Docker |
| O que roda | dev, prod, Argo CD, cert-manager, verificação de imagem, Prometheus, Grafana, Loki e Alloy |
| Fonte | Prometheus do próprio cluster: cAdvisor a cada 10 s e kube-state-metrics a cada 30 s, retenção de 3 dias |
| Janela | 22/12/2026 13:00:00 a 25/12/2026 13:00:00 UTC |
| Cluster desligado | 23/12 17:44 a 24/12 14:19 UTC (20,6 h) |
| Amostras de um container presente a janela toda | cerca de 18.500, ou 51,4 h |
| Tráfego | baixo: a CPU da API chegou no máximo a 28m por réplica em janelas de 5 minutos |

A janela inclui uma troca de versão do Argo CD (3.6.6 para 3.6.7), do cert-manager (1.21.3 para 1.21.4) e do Alloy (1.22.0 para 1.22.1) em 25/12 às 00:47 UTC.

## Por namespace

Memória em MiB (working set) e CPU em milicores. As colunas de uso são da soma instantânea dos containers do namespace, réplicas incluídas. Os requests são os dos pods em execução no fim da janela.

No fim da janela, 20 dos 41 containers não tinham request de memória. Na mediana da janela, os sem request usaram 580 MiB, e os com request, 2.105 MiB, 74% do que pediam.

| Namespace | Containers (sem request de memória) | Mem request | Mem mediana | Mem p95 | Mem máx | CPU request | CPU média | CPU p95 | CPU máx |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| monitoring | 13 (2) | 1.810 | 1.626 | 1.695 | 1.774 | 415 | 63 | 87 | 220 |
| argocd | 4 (4) | 0 | 275 | 283 | 325 | 0 | 8 | 11 | 48 |
| cosign-system | 2 (0) | 256 | 209 | 210 | 294 | 200 | 10 | 15 | 80 |
| kube-system | 10 (8) | 140 | 167 | 171 | 174 | 200 | 8 | 11 | 23 |
| tasks-prod | 3 (0) | 384 | 137 | 159 | 258 | 300 | 22 | 34 | 113 |
| cert-manager | 3 (3) | 0 | 116 | 118 | 120 | 0 | 2 | 3 | 14 |
| tasks-dev | 3 (0) | 256 | 100 | 108 | 133 | 170 | 21 | 33 | 93 |
| node-exporter | 3 (3) | 0 | 53 | 55 | 57 | 0 | 2 | 4 | 14 |
| Plataforma | 35 (20) | 2.206 | 2.415 | 2.491 | 2.538 | 815 | 94 | 133 | 312 |
| Aplicação | 6 (0) | 640 | 242 | 262 | 356 | 470 | 43 | 67 | 187 |
| Total | 41 (20) | 2.846 | 2.650 | 2.726 | 2.765 | 1.285 | 138 | 201 | 483 |

Os limites de memória somam 8.042 MiB (`monitoring` 4.672, `tasks-prod` 1.280, `cosign-system` 1.024, `tasks-dev` 896, `kube-system` 170). Só `tasks-dev` (2.000m) e `cosign-system` (400m) têm limite de CPU.

## Por container

Valores por réplica: com mais de uma, cada instante usa a réplica que mais consome. Memória em MiB, CPU em milicores, `-` quando não há request ou limite. "RSS" é a mediana de `container_memory_rss`.

| Namespace / container | Réplicas | Mem request / limite | Mem mediana | Mem p95 | Mem máx | RSS | CPU request / limite | CPU média | CPU p95 | CPU máx |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| monitoring / prometheus | 1 | 512 / 1536 | 702 | 753 | 816 | 628 | 200 / - | 30 | 45 | 138 |
| monitoring / grafana | 1 | 512 / 1024 | 403 | 412 | 484 | 261 | 25 / - | 15 | 21 | 39 |
| argocd / application-controller | 1 | - / - | 140 | 148 | 190 | 100 | - / - | 4 | 5 | 36 |
| cosign-system / policy-controller-webhook | 2 | 128 / 512 | 113 | 113 | 114 | 84 | 100 / 200 | 5 | 7 | 38 |
| monitoring / loki | 1 | 256 / 1024 | 108 | 134 | 181 | 81 | 100 / - | 8 | 10 | 21 |
| monitoring / alloy | 1 | 128 / 256 | 87 | 95 | 98 | 59 | 25 / - | 5 | 7 | 16 |
| monitoring / grafana-sc-datasources | 1 | 96 / 192 | 85 | 85 | 86 | 75 | 10 / - | 0 | 0 | 1 |
| monitoring / grafana-sc-dashboard | 1 | 96 / 192 | 84 | 99 | 99 | 76 | 10 / - | 1 | 1 | 3 |
| kube-system / traefik | 1 | - / - | 75 | 78 | 80 | 49 | - / - | 1 | 1 | 8 |
| argocd / repo-server | 1 | - / - | 72 | 75 | 86 | 27 | - / - | 1 | 2 | 10 |
| tasks-dev / api | 1 | 64 / 256 | 54 | 54 | 59 | 53 | 50 / 1000 | 1 | 2 | 15 |
| argocd / server | 1 | - / - | 52 | 53 | 70 | 34 | - / - | 1 | 2 | 4 |
| cert-manager / cainjector | 1 | - / - | 52 | 53 | 54 | 43 | - / - | 1 | 1 | 9 |
| tasks-prod / api | 2 | 128 / 384 | 51 | 52 | 60 | 50 | 100 / - | 1 | 2 | 28 |
| tasks-dev / postgres | 1 | 128 / 512 | 42 | 49 | 80 | 7 | 100 / 750 | 20 | 30 | 90 |
| cert-manager / controller | 1 | - / - | 38 | 40 | 43 | 25 | - / - | 1 | 1 | 6 |
| kube-system / metrics-server | 1 | 70 / - | 38 | 42 | 43 | 24 | 100 / - | 5 | 7 | 18 |
| tasks-prod / postgres | 1 | 128 / 512 | 34 | 56 | 61 | 8 | 100 / - | 20 | 30 | 87 |
| kube-system / coredns | 1 | 70 / 170 | 31 | 33 | 35 | 21 | 100 / - | 3 | 3 | 6 |
| monitoring / alertmanager | 1 | 32 / 128 | 30 | 33 | 34 | 20 | 10 / - | 0 | 1 | 2 |
| monitoring / kube-state-metrics | 1 | 48 / 128 | 27 | 35 | 35 | 19 | 10 / - | 1 | 1 | 3 |
| monitoring / operator do Prometheus | 1 | 64 / 128 | 25 | 45 | 47 | 24 | 10 / - | 3 | 4 | 16 |
| cert-manager / webhook | 1 | - / - | 25 | 27 | 28 | 14 | - / - | 0 | 1 | 1 |
| node-exporter / node-exporter | 3 | - / - | 18 | 19 | 25 | 10 | - / - | 1 | 2 | 5 |
| monitoring / alert-sink | 1 | 16 / 64 | 13 | 22 | 22 | 12 | 5 / - | 0 | 0 | 1 |

Passam do request o Prometheus, já na mediana, e, no p95, o `alert-sink` (22 contra 16 MiB), o `grafana-sc-dashboard` (99 contra 96) e o `alertmanager` (33 contra 32). Os 12 containers fora da tabela ficam abaixo de 25 MiB:

| Grupo | Containers | Mem máx por réplica | CPU máx por réplica |
| --- | --- | --- | --- |
| Sem request | `redis` do Argo CD, `local-path-provisioner`, `config-reloader` do Prometheus e do Alertmanager, 6 do `svclb-traefik` | 23 | 1 |
| Com request | `config-reloader` do Alloy (50 MiB, 10m), `wal-archiver` do dev (64 MiB, 20m) | 14 | 8 |

As somas também incluem, nos instantes em que existiram, os initContainers `migrate`, os Jobs de backup, o pod `postgres-pitr` e os pods `controls-probe` que `tests/controls/run.sh` cria.

## Versão atual do Argo CD, do cert-manager e do Alloy

Os pods trocados em 25/12 têm menos tempo de medição. A tabela separa a versão atual, do início do pod até o fim da janela, da janela inteira (mediana / p95 / máximo, em MiB).

| Container | Em medição desde (UTC) | Versão atual | Janela inteira | CPU máx atual |
| --- | --- | --- | --- | --- |
| argocd / application-controller | 25/12 00:48 | 96 / 106 / 139 | 140 / 148 / 190 | 36 |
| argocd / repo-server | 25/12 00:48 | 35 / 37 / 40 | 72 / 75 / 86 | 6 |
| argocd / server | 25/12 00:48 | 32 / 33 / 53 | 52 / 53 / 70 | 4 |
| argocd / redis | 25/12 07:29 | 6 / 6 / 6 | 9 / 11 / 12 | 2 |
| cert-manager / cainjector | 25/12 00:47 | 44 / 45 / 46 | 52 / 53 / 54 | 9 |
| cert-manager / controller | 25/12 00:47 | 26 / 27 / 27 | 38 / 40 / 43 | 3 |
| cert-manager / webhook | 25/12 00:47 | 15 / 17 / 18 | 25 / 27 / 28 | 1 |
| monitoring / alloy | 25/12 00:47 | 63 / 65 / 79 | 87 / 95 / 98 | 16 |

No cert-manager, o RSS mediano é o mesmo antes e depois da troca (controller 25, cainjector 43 e webhook 14 MiB), e a diferença está no cache de páginas que os pods antigos, no ar desde 14/12, tinham acumulado. A janela inteira é a referência mais segura para dimensionar um request.

## Conferência por outro caminho

Leituras às 13:08 UTC de 25/12, com os mesmos 41 containers:

| Total | Prometheus | kubectl | Diferença |
| --- | --- | --- | --- |
| Memória em uso (MiB) | 2.566 | 2.544 (`top pods`) | 22 (0,9%) |
| CPU em uso, sem o Prometheus | 125m | 166m (`top pods`) | 41m |
| Request de memória (MiB) | 2.846 | 2.846 (`describe nodes`) | 0 |
| Request de CPU | 1.285m | 1.285m (`describe nodes`) | 0 |

O `kubectl top` usa a janela do metrics-server e arredonda cada container para cima em milicores, e a consulta usou `rate` de 1 minuto. O Prometheus ficou fora da linha de CPU porque as consultas desta medição o levaram a 730m naquele momento, contra uma média de 30m na janela, que termina antes delas.

## Consultas

```bash
q() { kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 "$1"; }
FIM=$(date +%s)
S="job='kubelet',metrics_path='/metrics/cadvisor',container!='',container!='POD'"
RUN="and on (namespace,pod) (kube_pod_status_phase{phase='Running'} @ $FIM == 1)"
HASH="bcdfghjklmnpqrstvwxz2456789"
w() { echo "label_replace(label_replace($1,'workload','\$1','pod','(.*)'),'workload','\$1','pod','(.+?)(-[0-9]{8}|-[$HASH]{6,10})?-([$HASH]{5}|[0-9]+)')"; }
MEM="max by (namespace,pod,container) (container_memory_working_set_bytes{$S})"
CPU="max by (namespace,pod,container) (rate(container_cpu_usage_seconds_total{$S}[5m]))"
POR_REPLICA="max by (namespace,workload,container) ($(w "$MEM"))"
COM_REQUEST="max by (namespace,workload,container) ($(w "kube_pod_container_resource_requests{resource='memory'} @ $FIM or kube_pod_init_container_resource_requests{resource='memory'} @ $FIM"))"
```

Requests e limites por namespace (trocar `requests` por `limits` e `memory` por `cpu`) e containers sem request de memória:

```bash
q "sum by (namespace) (kube_pod_container_resource_requests{resource='memory'} @ $FIM $RUN)"
q "count by (namespace) (kube_pod_container_info @ $FIM $RUN unless on (namespace,pod,container) kube_pod_container_resource_requests{resource='memory'} @ $FIM)"
```

Uso somado por namespace, com mediana, p95 e máximo da memória e média, p95 e máximo da CPU. Sem o `by (namespace)`, sai o total:

```bash
q "quantile_over_time(0.5, (sum by (namespace) ($MEM))[3d:10s] @ $FIM)"
q "quantile_over_time(0.95, (sum by (namespace) ($MEM))[3d:10s] @ $FIM)"
q "max_over_time((sum by (namespace) ($MEM))[3d:10s] @ $FIM)"
q "avg_over_time((sum by (namespace) ($CPU))[3d:30s] @ $FIM)"
q "quantile_over_time(0.95, (sum by (namespace) ($CPU))[3d:30s] @ $FIM)"
q "max_over_time((sum by (namespace) ($CPU))[3d:30s] @ $FIM)"
```

Por réplica, com as mesmas funções (`container_memory_rss` no lugar do working set dá o RSS), e uso dos containers sem request:

```bash
q "quantile_over_time(0.95, ($POR_REPLICA)[3d:10s] @ $FIM)"
q "quantile_over_time(0.5, (sum($(w "$MEM") unless on (namespace,workload,container) $COM_REQUEST))[3d:10s] @ $FIM)"
```

## Como ler os números

- Pods `Succeeded` continuam em `kube_pod_container_resource_requests`. Sem o filtro de fase, o total de memória sobe de 2.846 para 3.633 MiB, e o do `tasks-prod` de 384 para 768 MiB.
- Cada nó do k3d anuncia os recursos do host inteiro. A capacidade é a de um nó: somar os três daria 24 vCPUs e 47.983 MiB que não existem.
- O máximo de um total é o maior valor da soma instantânea, 2.765 MiB. Somar o máximo de cada pod daria 4.342 MiB, porque contaria picos de instantes diferentes e réplicas já trocadas.
- O cAdvisor publica também o cgroup do pod e o container `POD`. Sem `container!=''` e `container!='POD'`, a mediana do `monitoring` vai de 1.626 para 3.257 MiB.
- O `agent-1` voltou com outro IP depois do religamento, e as séries dele se dividem em duas instâncias. O `max by (namespace,pod,container)` junta as duas.
- Working set inclui o cache de páginas ativo. A soma das medianas é 2.650 MiB de working set e 1.999 MiB de RSS, com as maiores razões nos Postgres (34 contra 8 MiB no prod).
- Medianas e percentis de grupos não somam exatamente o total: plataforma e aplicação dão 2.657 MiB, e o total é 2.650.
- A média de CPU considera só o tempo com o cluster ligado.
- API server, kubelet e os outros processos do K3s não são pods e ficam fora destas tabelas. A memória dos containers do k3d está em [Medições](medicoes.md#consumo-medido).

## De onde saíram os requests

| Containers | Origem do valor |
| --- | --- |
| API, Postgres, Loki e a CPU do Prometheus | Valores do primeiro commit dos manifests e do Terraform, de 07/12/2026, anteriores a qualquer medição. Os 100m de CPU da API no prod são o sinal de escala do HPA ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)) |
| Alertmanager e a CPU do `alert-sink` | Escolhidos com o roteamento de alertas, em 14/12/2026, também antes da medição |
| `wal-archiver` do dev | Escolhido com o arquivamento de WAL, em 21/12/2026 |
| policy-controller e `config-reloader` do Alloy | Padrão dos charts |
| CoreDNS e metrics-server | Padrão do K3s |
| Grafana e sidecars, operator do Prometheus, kube-state-metrics e Alloy | Uso típico em 3 dias, medido em 22/12/2026 ([Recursos dos pods](observabilidade.md#recursos-dos-pods)) |
| Memória do Argo CD, do cert-manager, do Prometheus e do `alert-sink` | p95 desta janela, nas duas seções abaixo |

Contra o uso desta janela, o request de memória da API do prod é 2,5 vezes a mediana, e os do Postgres, de 3 a 4 vezes. O do Prometheus ficava abaixo: pedia 512 MiB e usava 702.

## Requests de memória do Argo CD e do cert-manager

Durante a medição acima, estes 7 containers não tinham request. O request declarado nos values de cada chart é o p95 da janela inteira, que cobre também os pods antigos, arredondado para cima em múltiplos de 16 MiB.

| Container | p95 medido (MiB) | Máximo medido (MiB) | Request |
| --- | --- | --- | --- |
| argocd / application-controller | 148 | 190 | 160Mi |
| argocd / repo-server | 75 | 86 | 80Mi |
| argocd / server | 53 | 70 | 64Mi |
| argocd / redis | 11 | 12 | 16Mi |
| cert-manager / cainjector | 53 | 54 | 64Mi |
| cert-manager / controller | 40 | 43 | 48Mi |
| cert-manager / webhook | 27 | 28 | 32Mi |

Os sete somam 464 MiB, e com eles o total declarado passa de 2.846 para 3.310 MiB. Não há limite de memória nem request de CPU nesses containers. No chart do Argo CD, o initContainer `copyutil` do repo-server herda o mesmo bloco; como o valor é igual ao do container principal, o que o scheduler reserva para o pod continua sendo 80 MiB.

## Requests de memória do Prometheus e do alert-sink

Os dois passavam do próprio request na medição. O valor novo segue a mesma regra, p95 arredondado para cima em múltiplos de 16 MiB:

| Container | Request antigo | p95 medido (MiB) | Máximo medido (MiB) | Request | Limite |
| --- | --- | --- | --- | --- | --- |
| monitoring / prometheus | 512Mi | 753 | 816 | 768Mi | 1536Mi |
| monitoring / alert-sink | 16Mi | 22 | 22 | 32Mi | 64Mi |

O total declarado passa de 3.310 para 3.582 MiB. A [sonda do prod](observabilidade.md#sonda-do-prod), que veio depois desta janela, soma 32 MiB e 5m: 3.614 MiB e 1.290m. O modelo de custo abaixo não a inclui, e com ela o número de nós é o mesmo nos três cenários. O volume do Prometheus é `local-path` e prende o pod ao nó onde foi criado; esse nó tem 15.994 MiB alocáveis, e a soma dos três nós cabe em um só.

## Modelo de custo

```text
custo mensal = nós × preço do nó por hora × horas ligadas + GiB de disco × preço do GiB por mês
nós = teto(máx(request de memória ÷ memória que sobra num nó, request de CPU ÷ CPU que sobra num nó))
```

O request é o dos pods que não são de DaemonSet, e o que sobra num nó é o alocável que o Kubernetes anuncia menos o que os DaemonSets pedem. Aqui os DaemonSets não têm request e o k3d não reserva nada, então sobra o nó inteiro. Num nó real o alocável é menor que o tamanho da máquina, e é ele que entra na conta. O resultado é o mínimo de nós, porque a fórmula não considera o encaixe dos pods em cada um.

As entradas deste cluster:

| Entrada | Valor | Origem |
| --- | --- | --- |
| Request de memória | 3.582 MiB | 2.846 medidos, mais 464 do Argo CD e do cert-manager, mais 272 do Prometheus e do `alert-sink` |
| Request de CPU | 1.285m | medido |
| Disco | 17 GiB | `kubectl get pvc -A`: `monitoring` 10, `tasks-dev` 4, `tasks-prod` 3 |

O disco é cobrado o mês inteiro, com os nós ligados ou não, e pelo tamanho pedido.

### Cenários com preços de exemplo

Os preços são exemplos, numa unidade monetária genérica (u.m.), e o leitor troca pelos seus. O disco vale 1 u.m. por GiB por mês em todas as linhas. "24 h por dia" são 730 horas no mês, e "horário comercial" são 220 (10 horas em 22 dias).

| Nó | Preço do nó (u.m./h) | Nós (memória; CPU) | 24 h por dia (u.m./mês) | Horário comercial (u.m./mês) |
| --- | --- | --- | --- | --- |
| 2 vCPUs, 2 GiB | 1,0 | 2 (1,75; 0,64) | 1.477 | 457 |
| 2 vCPUs, 4 GiB | 1,5 | 1 (0,87; 0,64) | 1.112 | 347 |
| 8 vCPUs, 15.994 MiB (o deste cluster) | 6,0 | 1 (0,22; 0,16) | 4.397 | 1.337 |

A primeira linha, a 24 horas por dia, refeita à mão:

```text
nós   = teto(máx(3.582 ÷ 2.048; 1.285 ÷ 2.000)) = teto(máx(1,75; 0,64)) = 2
custo = 2 × 1,0 × 730 + 17 × 1,0 = 1.460 + 17 = 1.477 u.m.
```

Os nós pequenos são os casos apertados, porque a tabela usa o tamanho nominal como alocável. No de 2 GiB, um alocável abaixo de 1.791 MiB leva a 3 nós. No de 4 GiB, os requests ocupam 87% dele, e com um alocável abaixo de 3.582 MiB a conta passa a 2 nós. A conta é só de capacidade, e um nó sozinho não dá redundância. O control plane do K3s não é pod e não entra nos requests, então um cluster autogerenciado precisa de memória além desta conta. Aqui, em 20/12, os containers do k3d somavam 5,2 GiB e os pods 2.761 MiB: cerca de 2,5 GiB eram do próprio K3s e do cache de páginas ([Consumo medido](medicoes.md#consumo-medido)).

### Rateio por namespace

Cada container entra com o maior entre o request e o uso p95 por réplica, vezes o número de réplicas, já com os 9 requests novos. A coluna de custo usa o cenário de 1.477 u.m.: os 1.460 dos nós são divididos pela parcela de memória, que é o recurso que define o número de nós, e os 17 do disco vão para quem pediu o volume. Assim a capacidade ociosa é rateada na mesma proporção. O total de memória do rateio, 3.787 MiB, passa em 205 MiB dos 3.582 de request, quase tudo de containers que não têm request. Por esse total, o nó de 4 GiB ficaria com 92% do tamanho nominal ocupado. As parcelas estão arredondadas, e a soma delas pode diferir em 1 do total.

| Namespace | Memória (MiB) | Memória (%) | CPU (m) | CPU (%) | Disco (GiB) | Custo no exemplo (u.m.) |
| --- | --- | --- | --- | --- | --- | --- |
| monitoring | 2.127 | 56,2 | 415 | 31,8 | 10 | 830 |
| tasks-prod | 384 | 10,1 | 300 | 23,0 | 3 | 151 |
| argocd | 320 | 8,4 | 11 | 0,9 | 0 | 123 |
| cosign-system | 256 | 6,8 | 200 | 15,3 | 0 | 99 |
| tasks-dev | 256 | 6,8 | 170 | 13,0 | 4 | 103 |
| kube-system | 243 | 6,4 | 201 | 15,4 | 0 | 94 |
| cert-manager | 144 | 3,8 | 3 | 0,3 | 0 | 56 |
| node-exporter | 58 | 1,5 | 5 | 0,4 | 0 | 22 |
| Plataforma | 3.147 | 83,1 | 836 | 64,0 | 10 | 1.223 |
| Aplicação | 640 | 16,9 | 470 | 36,0 | 7 | 254 |
| Total | 3.787 | 100,0 | 1.306 | 100,0 | 17 | 1.477 |

### O que se paga hoje e o que muda num serviço gerenciado

No notebook não há nó nem disco alugado, e o custo é a energia: watts × horas ÷ 1.000 × tarifa do kWh, com as três entradas informadas por quem lê.

Num serviço gerenciado a fórmula ganha termos: a taxa do control plane por hora, o balanceador por hora e o tráfego de saída por GiB. As entradas acima vêm de um homelab com tráfego baixo e não dimensionam um ambiente de produção.
