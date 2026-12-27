# Observabilidade, SLOs e alertas

[Voltar ao README](../README.md)

## Observabilidade

| O quê | Onde |
| --- | --- |
| Grafana | http://grafana.localhost:8080, usuário `admin`, senha no Secret `grafana-admin` (o comando sai em `terraform -chdir=infra/terraform output -raw grafana_admin_password_command`). Para trocar a senha, suba o default de `grafana_admin_password_revision` em `infra/terraform/variables.tf` num PR, anote a `resourceVersion` do Secret, rode o apply depois do merge, confira que ela mudou ([Troca de senha](runbooks/platform.md#troca-de-senha)) e em seguida `kubectl rollout restart deploy/kube-prometheus-stack-grafana -n monitoring --context k3d-homelab`, porque o Grafana só lê a senha ao iniciar |
| Dashboard da API | Grafana, "Tasks API": os dois SLOs em 1 h e 6 h, a sonda do prod, a idade do último backup, req/s por rota, % de 5xx da aplicação, latência p95 e p99, réplicas prontas e as do HPA, CPU usada sobre o request, respostas 5xx, 499 e 429 do Traefik, e logs, com seletor de ambiente |
| Métricas da API | `prometheus-flask-exporter` na porta 9100, agrupadas por rota (`url_rule`) para não criar uma série por id |
| Métricas do Ingress | Traefik, por `PodMonitor` |
| Métricas da plataforma | Loki, Alloy e policy-controller (2 pods), por `ServiceMonitor` dos charts. A queda de qualquer um dispara o `TargetDown` do chart ([Logs](#logs-do-alloy-ao-loki)) |
| Sonda do prod | blackbox exporter, `HEAD /ready` do `tasks-prod` pelo Traefik a cada 30 s ([Sonda do prod](#sonda-do-prod)) |
| Alertas | 162 regras com o chart 96.9.5: 138 padrão do kube-prometheus-stack e 24 deste projeto ([Alertas do projeto](#alertas-do-projeto)). Todas aparecem em Alerting no Grafana e no Prometheus e passam pelo Alertmanager ([Roteamento de alertas](#roteamento-de-alertas)) |
| Logs | Alloy lê os logs de todos os pods pela API do Kubernetes e envia ao Loki com os labels `namespace`, `pod`, `container` e `app`. [Entrega ao Loki](#logs-do-alloy-ao-loki) |
| Recursos | Grafana, os dois sidecars dele, prometheus-operator, kube-state-metrics e Alloy têm `requests` e limite de memória, sem limite de CPU ([Valores](#recursos-dos-pods)) |

Consultas úteis no Explore:

```promql
sum by (url_rule, method) (rate(flask_http_request_duration_seconds_count{namespace="tasks-dev"}[5m]))
```

Um método fora de `GET`, `HEAD`, `POST`, `PUT`, `DELETE`, `OPTIONS` e `PATCH` entra nas métricas da API como `method="OTHER"`. Antes, cada método inventado pelo cliente criava séries novas: 20 deles deixaram 21 séries em `flask_http_request_total`, contra 3 hoje. O access log do gunicorn continua com o método recebido.

```logql
{namespace="tasks-dev", app="tasks-api"} |= "POST /tasks"
```

### Alertas do projeto

Os 24 ficam em `additionalPrometheusRulesMap`, e cada um leva a anotação `runbook_url` para a seção dele: 8 no [runbook da API](runbooks/tasks-api.md), 11 no [da plataforma](runbooks/platform.md) e 5 no [de backup](runbooks/backup.md). Sete existem porque outros dependem deles para disparar ou valer. `TraefikMetricsDown`, `CertManagerMetricsAbsent`, `ArgoMetricsAbsent` e `OffsiteBackupMetricAbsent` avisam que falta a métrica de outro alerta. Os outros três:

- `PolicyControllerWebhookDown`, `critical`: sem o webhook, o status do prod congela e o `TasksApiNoReplicasAvailable` fica cego.
- `KubeStateMetricsDown`, `critical`: sem o kube-state-metrics, o `PolicyControllerWebhookDown`, o `TasksApiNoReplicasAvailable` e os alertas de backup no cluster ficam mudos.
- `PolicyControllerWebhookMissing`: o webhook saiu da API do Kubernetes, e aí o prod aceita imagem sem verificar, o contrário do que acontece com o webhook fora.

### SLOs

Os dois SLOs valem para o `tasks-prod` e são medidos no router do Traefik, que registra cada resposta que devolve, inclusive o 503 de quando nenhum pod está pronto. As métricas de router são ligadas por um `HelmChartConfig` em `infra/terraform/traefik.tf` (`addRoutersLabels`). A primeira versão usava as do service: com a API escalada a zero, o Traefik respondeu 503 a 20 req/s, esses 503 só ficaram na métrica do entrypoint, que mistura dev e prod, e a razão de erro ficou em 0 durante a queda inteira.

| SLO | SLI | Meta em 30 dias | Orçamento de erro |
| --- | --- | --- | --- |
| Disponibilidade | Respostas fora de 5xx, 499 e 429 sobre o total (`traefik_router_requests_total`) | 99,5% | 0,5% das requisições |
| Latência | Requisições fora de 5xx, 499 e 429 respondidas em até 300 ms (bucket `le="0.3"` de `traefik_router_request_duration_seconds`) | 99% | 1% das requisições fora de 5xx, 499 e 429 |

De onde vêm as metas e o que acontece quando um alerta de queima dispara está na [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md).

O que entra na conta:

- Só o service da API (`tasks-<namespace>-tasks-api-http@kubernetes`). O router que redireciona HTTP para HTTPS fica de fora; se entrasse, cada redirecionamento contaria como resposta boa.
- O 499, de quando o cliente desiste, conta como erro desde a rodada 3 de [HPA sob carga](medicoes.md#hpa-sob-carga): o k6 registrou 41 timeouts, o Traefik registrou 499 e nenhum 5xx, e a razão de erro ficou em 0.
- O 429 conta como erro porque o limite é do host, não do cliente: quem passa dele gasta a cota de todos ([ADR 0006](adr/0006-rate-limit-global-por-host.md)).
- A latência deixa de fora os três. O 503 e o 429 saem na hora e, contados como requisições rápidas, fariam a latência parecer melhor justo quando o serviço recusa trabalho.
- `method="HEAD"` fica fora dos dois SLOs, para a [sonda](#sonda-do-prod) não contar como visita.

O que fica fora da medição:

- Uma conexão que cai antes de chegar ao Traefik, como os 29 EOF da mesma rodada 3, não aparece em métrica nenhuma dele.
- O Traefik tem uma réplica. Se ele cai, o prod para e os SLOs ficam sem dado; quem avisa é a sonda e depois o `TraefikMetricsDown`, `critical`, 5 min depois da última coleta. A sonda não dispara com menos de 1 min e meio de queda, e a troca do Traefik para outro nó levou de 80 a 107 s ([Perda de um nó](medicoes.md#perda-de-um-nó)): essa parada pode passar sem nenhum alerta do prod.
- O Prometheus guarda 3 dias, então o orçamento restante do mês não é calculado; os fatores de queima usam a conta de 30 dias.

As regras de gravação calculam as duas razões e a taxa de requisições por namespace em janelas de 5 min, 30 min, 1 h, 2 h, 6 h e 1 dia (`tasks_api:slo_errors:ratio_rate1h`, `tasks_api:slo_slow:ratio_rate5m` e assim por diante). Os alertas seguem o modelo de várias janelas e várias taxas de queima do SRE Workbook do Google:

| Alerta | Condição | Severidade |
| --- | --- | --- |
| `...BudgetBurnFast` | Queima 14,4 vezes acima do previsto em 1 h e em 5 min, ou 6 vezes em 6 h e em 30 min | `critical` |
| `...BudgetBurnSlow` | Queima 3 vezes acima do previsto em 1 dia e em 2 h | `warning` |

- A janela curta faz o alerta parar logo depois que o problema acaba.
- Cada par exige pelo menos 50 requisições na janela longa (na latência, 50 fora de 5xx, 499 e 429), para um smoke com um 503 entre cinco chamadas não acordar ninguém. Uma falha contínua com pouco tráfego ainda dispara: com 30 requisições por hora, todas 5xx, o par de 6 h passa do piso depois de cerca de 1 h 40 min de falha.
- Os buckets do histograma ficam fixos em `traefik.tf` (`0.1,0.3,1.2,5.0`, os padrões do Traefik), porque a regra depende do bucket de 300 ms existir.
- O `loadtest/hpa.js` usa as mesmas metas como limites do k6 (`p(99)<300` e `rate<0.005` de falhas).

#### Teste das regras

O CI roda `promtool check rules` e `promtool test rules` sobre `tests/prometheus/`. Os casos de SLO, em `tasks-api.test.yml`:

| Tráfego | O que dispara |
| --- | --- |
| 10% de 5xx no prod | Os dois alertas de disponibilidade |
| 2% de 5xx | Só o lento |
| 0,2% de 5xx, ou 50% de 5xx no dev | Nenhum |
| 100% de 5xx com 30 requisições por hora | Nenhum aos 70 min, abaixo do piso; os dois às 7 h |
| 20% de 499 | Os dois de disponibilidade e nenhum de latência |
| Um terço das requisições acima de 300 ms | Os dois de latência |
| 50% de 503 rápidos com 10% de lentas entre as outras; 80% de 429 rápidos com 25% de 200 lentas | O rápido de latência dispara nos dois casos, e o lento também no dos 429: a resposta rápida de erro não esconde a lenta. Os 429 disparam também o rápido de disponibilidade |
| Dez vezes mais 302 no router de redirecionamento | Os 10% de 5xx e os 20% de lentas continuam disparando |

Os casos de tempo:

- Queda total depois de 2 h a 20 req/s: o alerta rápido sai 6 min depois dos primeiros erros.
- Queda total depois de 7 h a 20 req/s, com a janela de 6 h sem erros: só o par de 1 h dispara, 7 min depois do primeiro erro.
- Depois de 10 min de queda, o alerta some entre 25 e 35 min após a volta, quando a janela de 30 min esvazia, mesmo com a razão de 1 h ainda em 17%.

Para outras taxas de erro, a condição do par de 1 h fica verdadeira depois de `0,072 × 60 min ÷ taxa de erro` (4,3 min com tudo falhando, 43 min com 10%), mais o `for` de 2 min.

Os outros alertas da API, os de plataforma, de backup e da sonda têm casos nos demais arquivos da pasta e no mesmo `tasks-api.test.yml`, com o lado que dispara e o que não dispara: certificado com 19 dias de validade alerta, com 25 não.

#### No cluster

Em 14/12/2026 a API do prod foi escalada a zero duas vezes, a 20 req/s. Na segunda, o alerta rápido chegou ao receiver em 4 min 24 s, porque a primeira queda ainda estava na janela de 6 h. Numa primeira queda com essa janela limpa vale o caso do promtool, 7 min do primeiro erro ao `firing`, mais a coleta e o `group_wait` de 30 s até o receiver. Nos dois casos, o alerta da causa (`TasksApiNoReplicasAvailable`, `for: 2m`) chega antes do de SLO. A linha do tempo está em [Alertas de SLO no cluster](medicoes.md#alertas-de-slo-no-cluster).

### Sonda do prod

O prod quase não tem visita, e os SLOs só medem o que chega ao router dele no Traefik. Uma queda sem ninguém olhando não gera erro. O blackbox exporter (`infra/terraform/probe.tf`) faz um `HEAD /ready` a cada 30 s pelo caminho do cliente: Service do Traefik, host `tasks.localhost`, HTTPS com a CA do projeto verificada. O `/ready` consulta o Postgres, então um 200 passa pelo Ingress, pela API e pelo banco. Fica de fora o load balancer do k3d, entre a 8443 do host e o Traefik.

O HEAD separa a sonda das visitas: as regras de SLO excluem `method="HEAD"`, e um cliente que use HEAD também fica fora da conta. O `/ready` responde o mesmo status a GET e a HEAD, medido com 200 e 503 atrás do Traefik 3.6.13 e do 3.8.2. O painel de erros do Traefik no dashboard mostra tudo, inclusive a sonda.

O `TasksApiProbeFailing` ([runbook](runbooks/tasks-api.md#tasksapiprobefailing)) é `critical` e dispara quando menos de 65% das sondas dos últimos 5 min deram 200, por 1 min: 4 falhas em 10. Numa queda total, são 2 min e meio depois da primeira sonda com erro. Uma queda de menos de 1 min e meio não alerta, nem uma falha a cada três sondas. Se a série some, porque o exporter parou, o alerta dispara 6 min depois da última amostra. Depois que o prod volta, ele leva até uns 4 min para resolver.

A CA vem de um Certificate do cert-manager no próprio `monitoring`, o `blackbox-exporter-ca`. O Secret `homelab-ca`, no `cert-manager`, tem a chave que assina e não pode ser montado de outro namespace. O Secret novo traz o `ca.crt` junto com um certificado de 90 dias que ninguém usa, e o pod monta só o `ca.crt`. Uma CA diferente faz a sonda falhar com `x509: certificate signed by unknown authority`.

O rate limit do Traefik é por host ([Entrada](seguranca.md#entrada)): a sonda divide a cota com os clientes e gasta 1 requisição a cada 30 s, das 12.000 que cabem nesse tempo. Se o tráfego estourar o limite, ela pode receber 429, como qualquer cliente.

O `tests/probe/run.sh` apaga o Ingress do prod no `from-scratch`, espera o alerta e manda 200 visitas. O Traefik responde 404 a todas, conta no entrypoint, e o contador do router do prod não sobe: por isso nenhum alerta de SLO reage a essa queda. No fim, ou se falhar no meio, o ensaio devolve o Ingress com o `prod-sync.sh`.

Medido em 26/12/2026: sem a sonda, nenhum alerta em 243 s ([run 51900307813](https://github.com/theunrealryan/homelab-k8s/actions/runs/51900307813)). Com ela, o `TasksApiProbeFailing` disparou 153 s depois da queda e resolveu 197 s depois da volta, sem alerta de SLO disparado ou pendente ([run 51908305492](https://github.com/theunrealryan/homelab-k8s/actions/runs/51908305492), job `after`). O exporter chegou a 11 MiB nos primeiros minutos, e o request é de 32 MiB, como o do `alert-sink`.

### Seletores contra séries reais

O `promtool test rules` usa séries sintéticas, então uma regra ou um painel que consulta uma métrica ou um label que não existe passa nele, como aconteceu com a primeira versão dos SLOs. O `tests/signals/run.sh`, no job `from-scratch`, cobre essa lacuna no cluster pronto, depois de um `GET /tasks` no prod e outro no dev:

1. Lê todas as regras de alerta e de gravação dos arquivos YAML e todas as consultas dos dashboards em JSON, e pede ao Prometheus a árvore de cada expressão em `/api/v1/parse_query`, um endpoint que a documentação marca como experimental. Nos dashboards, `$__rate_interval` e as variáveis de template viram valores antes do parse; uma variável `multi`, `includeAll` ou de tipo não suportado falha o teste em vez de passar calada.
2. Consulta cada seletor no Prometheus, e cada seletor de stream do painel de logs no Loki. A saída de cada regra de gravação também conta. Quem não acha série é consultado de novo a cada 5 s por até 100 s (`SIGNALS_WAIT_SECONDS`), porque as séries de `rate` levam alguns minutos para nascer.
3. Lista na falha o arquivo, a regra ou o painel, o seletor e um diagnóstico: métrica inexistente, ou o matcher que elimina as séries com os valores que o label tem.

Só o seletor é avaliado, não a expressão inteira: `up{job="tasks-api"} == 0` precisa que a série `up` exista, sem que o alerta esteja disparando.

As exceções ficam em `EXEMPTIONS`, em `tests/signals/check.py`, cada uma com o motivo. Uma exceção com `label` ainda exige que a métrica exista com qualquer valor desse label, e uma que não corresponde mais a nenhum seletor do repositório falha o teste. São nove, de dois tipos:

- Oito de evento, em que a série só nasce quando algo acontece: um 5xx, um Job que falhou, um container preso, uma Application fora de sync, a cópia do backup para fora do cluster, que o runner não faz. Se a série aparece durante o bootstrap, o teste só registra `com série` no log.
- Uma estrutural, a das duas consultas do HPA no painel Réplicas da API: só o overlay do prod tem HPA, então no dev o painel mostra só as réplicas prontas. Se o seletor passa a achar série, o teste falha, para a lista não envelhecer.

Com três quebras de propósito num branch descartável (um valor de `service`, um nome de label e um nome de métrica errados), o teste falhou e apontou cada uma, com arquivo e seletor ([run 50941028327](https://github.com/theunrealryan/homelab-k8s/actions/runs/50941028327), 22/12/2026).

### Logs do Alloy ao Loki

O `AlloyNotDeliveringLogs` dispara quando a taxa de `loki_write_sent_entries_total` numa janela de 10 min, as entradas que o `loki.write` entregou ([documentação do componente](https://grafana.com/docs/alloy/v1.22/reference/components/loki/loki.write/)), fica em zero por mais 10 min, cerca de 20 min depois de o envio parar, ou quando a série não existe por 10 min. Ele cobre dois casos que o `TargetDown` não cobre:

- o Alloy de pé, com `up` em 1, que não entrega porque o Loki caiu ou porque ele não alcança a API do Kubernetes;
- o Alloy sem nenhum target (Deployment em zero réplicas, ServiceMonitor removido), em que `up` some e o `TargetDown` não tem série para dividir.

O Alloy que cai com o target ainda registrado dispara os dois, e o `KubePodNotReady` depois de 15 min.

Nenhum alerta vê a perda parcial. O Alloy pede à API o log do container atual, então um container que morre antes de o Alloy subir não chega ao Loki. No boot de 24/12/2026, a comparação de `/var/log/pods` com o Loki achou 128 linhas nessa situação, de cinco containers do `agent-1`, num total de 142.528 de 23 a 26/12. Enquanto o pod existe, `kubectl logs --previous` ainda mostra o último container morto.

O `TargetDown` do chart dispara com mais de 10% dos targets de um `job`, `namespace` e `service` fora por 10 min, e cobre também o Loki e o policy-controller, em que um dos dois pods fora dá 50%. Conferido com o `promtool test rules` sobre a regra renderizada do chart 94.5.0, fora do CI, nos três componentes.

### Log de acesso do Traefik

O SLO é medido no Traefik, e um 429, um 499 ou um 503 sem pod pronto nem chega ao log da API. O `infra/terraform/traefik.tf` liga o log de acesso em JSON só para 429, 499, 5xx e respostas de 300 ms ou mais, os critérios do SLO, em todas as rotas que ele serve. Uma resposta 200 rápida, a sonda inclusive, não é registrada. O Alloy leva as linhas ao Loki, e o runbook tem a [consulta](runbooks/tasks-api.md#qual-requisição-falhou).

Cada linha traz método, host, caminho com a *query string*, pod de destino e duração. Os cabeçalhos ficam fora, o padrão do Traefik. O IP registrado é interno do cluster, porque o load balancer do k3d [esconde o do cliente](seguranca.md#entrada). O `tests/ingress/access-log.sh` confere no `from-scratch` que um 503 chega ao Loki e que uma resposta rápida não.

### Recursos dos pods

Os requests e limites do Grafana, dos dois sidecars dele, do operator, do kube-state-metrics e do Alloy vieram do Prometheus em 22/12/2026 (UTC), com o pico de memória e o p95 de CPU de 3 dias. O request de memória fica perto do uso típico, e o limite em cerca de 2 vezes o pico no Grafana (540 MiB), nos sidecars (98 e 86) e no Alloy (120). No operator (48) e no kube-state-metrics (36), o limite de 128 MiB dá 2,7 e 3,6 vezes. Não há limite de CPU ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)). Os valores atuais contra o uso estão em [Capacidade](capacidade.md#por-container).

### Roteamento de alertas

O Alertmanager do kube-prometheus-stack agrupa por `alertname` e `namespace` e manda tudo para um único receiver, `sink`: um webhook em Python (`infra/terraform/files/alert-sink.py`) que grava cada alerta como uma linha JSON no próprio log, que o Loki coleta. Nos alertas do chart, o nome do pod, do nó ou do job afetado só aparece no campo `description`. O receiver é um log dentro do cluster: ninguém recebe mensagem e, se o Prometheus ou o Alertmanager pararem, nada de fora percebe.

```bash
kubectl logs deploy/alert-sink -n monitoring --context k3d-homelab
```

- Um `critical` cala o `warning` do mesmo alerta (padrão do chart), e o `...BudgetBurnFast` cala o `...BudgetBurnSlow` do mesmo SLO e namespace, pelo label `slo`, enquanto está ativo.
- Uma queda ainda chega como dois alertas, a causa (`TasksApiNoReplicasAvailable`) e o sintoma (`...BurnFast`), e o `...BurnSlow` pode chegar depois que o rápido resolve.
- `TasksApiNoReplicasAvailable` é `critical` no prod e `warning` no dev, onde os alertas de SLO não valem. `TasksApiTargetDown` é `warning`, porque indica só a perda da coleta.
- `Watchdog` e `InfoInhibitor` vão para o receiver `null`.

O CI valida a configuração com `amtool check-config` e testa as rotas com `amtool config routes test`: os alertas de backup e de API caem no `sink` e o `Watchdog` no `null`. No `from-scratch`, o `tests/signals/delivery.sh` manda um alerta ao Alertmanager e espera a linha dele no log do `alert-sink`: a porta do webhook ou a NetworkPolicy erradas passariam no `amtool`. Em 26/12/2026, no cluster local, levou 32 s, dos quais 30 s são o `group_wait`.

Medido em 14/12/2026 no dev, com a API escalada a zero: o `TasksApiNoReplicasAvailable` chegou ao sink em 182 s (o `for: 2m`, a coleta e a avaliação a cada 30 s e o `group_wait` de 30 s), e o `resolved`, 296 s depois da volta, preso no `group_interval` de 5 min.
