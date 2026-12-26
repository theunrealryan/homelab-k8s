# Observabilidade, SLOs e alertas

[Voltar ao README](../README.md)

## Observabilidade

| O quê | Onde |
| --- | --- |
| Grafana | http://grafana.localhost:8080, usuário `admin`, senha no Secret `grafana-admin` (o comando sai em `terraform -chdir=infra/terraform output -raw grafana_admin_password_command`). Para trocar a senha, suba o default de `grafana_admin_password_revision` em `infra/terraform/variables.tf` num PR, anote a `resourceVersion` do Secret, rode o apply depois do merge, confira que ela mudou ([Troca de senha](runbooks/platform.md#troca-de-senha)) e em seguida `kubectl rollout restart deploy/kube-prometheus-stack-grafana -n monitoring --context k3d-homelab`, porque o Grafana só lê a senha ao iniciar |
| Dashboard da API | Grafana, "Tasks API": req/s por rota, % de 5xx da aplicação, latência p95 e p99, réplicas prontas e as do HPA, CPU usada sobre o request, respostas 5xx, 499 e 429 do Traefik, e logs, com seletor de ambiente |
| Métricas da API | `prometheus-flask-exporter` na porta 9100, agrupadas por rota (`url_rule`) para não criar uma série por id |
| Métricas do Ingress | Traefik, por `PodMonitor` |
| Métricas da plataforma | Loki, Alloy e policy-controller (2 pods), por `ServiceMonitor` dos charts. A queda de qualquer um deles dispara o `TargetDown` do chart, que olha cada `job` e `namespace`: mais de 10% dos targets fora por 10 min. A NetworkPolicy deixa o Prometheus entrar no Alloy (12345) e no policy-controller (9090); o Loki já aceitava |
| Sonda do prod | blackbox exporter, `HEAD /ready` do `tasks-prod` pelo Traefik a cada 30 s ([Sonda do prod](#sonda-do-prod)) |
| Alertas | 162 regras de alerta com o chart 96.9.5: 138 padrão do kube-prometheus-stack, como `KubePodCrashLooping` e `KubePersistentVolumeFillingUp`, com `runbook_url` para os runbooks do prometheus-operator; e 24 deste projeto, em `additionalPrometheusRulesMap`: a queima do orçamento de erro dos SLOs do prod ([SLOs](#slos)), `TasksApiNoReplicasAvailable`, `TasksApiProbeFailing` ([Sonda do prod](#sonda-do-prod)), `TasksApiTargetDown`, `TraefikMetricsDown`, `PodStuckCreateContainerError`, `AlloyNotDeliveringLogs` ([Logs](#logs-do-alloy-ao-loki)), `NamespaceAdmissionLabelMissing` ([Quebra de vidro](entrega.md#quebra-de-vidro)), `CertificateExpiringSoon` e `CertManagerMetricsAbsent` ([TLS](entrega.md#tls)), os três do Argo CD ([Argo CD](entrega.md#argo-cd)), os cinco de backup ([Backup agendado](backup-dr.md#backup-agendado) e [Cópia fora do cluster](backup-dr.md#cópia-fora-do-cluster)) e três sobre o que os outros precisam para disparar ou valer: `PolicyControllerWebhookDown` ([runbook](runbooks/platform.md#policycontrollerwebhookdown)), `critical` porque sem o webhook o status do prod congela e o `TasksApiNoReplicasAvailable` fica cego; `KubeStateMetricsDown` ([runbook](runbooks/platform.md#kubestatemetricsdown)), `critical` porque sem o kube-state-metrics esses dois e os alertas de backup ficam mudos; e `PolicyControllerWebhookMissing` ([runbook](runbooks/platform.md#policycontrollerwebhookmissing)), para o webhook que saiu da API do Kubernetes: aí o prod aceita imagem sem verificar, o contrário do que acontece com o webhook fora. Todos aparecem em Alerting no Grafana e no Prometheus e passam pelo Alertmanager ([Roteamento de alertas](#roteamento-de-alertas)). Cada alerta do projeto leva a anotação `runbook_url`, que aponta para a seção dele em [`docs/runbooks`](runbooks) |
| Logs | Alloy lê os logs de todos os pods pela API do Kubernetes e envia ao Loki com os labels `namespace`, `pod`, `container` e `app`. [Entrega ao Loki](#logs-do-alloy-ao-loki) |
| Recursos | Grafana, os dois sidecars dele, prometheus-operator, kube-state-metrics e Alloy têm `requests` e limite de memória, sem limite de CPU ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)). [Valores](#recursos-dos-pods) |

Consultas úteis no Explore:

```promql
sum by (url_rule, method) (rate(flask_http_request_duration_seconds_count{namespace="tasks-dev"}[5m]))
```

Um método fora de `GET`, `HEAD`, `POST`, `PUT`, `DELETE`, `OPTIONS` e `PATCH` entra nas métricas da API como `method="OTHER"`. Antes, cada método inventado pelo cliente criava séries novas: 20 deles deixaram 21 séries em `flask_http_request_total`, contra 3 hoje. O access log do gunicorn continua com o método recebido.

```logql
{namespace="tasks-dev", app="tasks-api"} |= "POST /tasks"
```

### SLOs

Os dois SLOs valem para o `tasks-prod` e são medidos no Traefik, que registra cada resposta que devolve, inclusive o 503 de quando nenhum pod está pronto, o 499 de quando o cliente desiste antes da resposta e o 429 do rate limit. As métricas são as do router, ligadas por um `HelmChartConfig` do Traefik do K3s em `infra/terraform/traefik.tf` (`addRoutersLabels`). A primeira versão usava as métricas do service, e com a API escalada a zero o Traefik respondeu 503 a 20 req/s sem que nenhum deles aparecesse em `traefik_service_requests_total`: o 503 só ficava na métrica do entrypoint, que mistura dev e prod. A razão de erro do SLO ficou em 0 durante a queda inteira. A métrica do router registra o mesmo 503 com o label `service` da API:

| SLO | SLI | Meta em 30 dias | Orçamento de erro |
| --- | --- | --- | --- |
| Disponibilidade | Respostas fora de 5xx, 499 e 429 sobre o total (`traefik_router_requests_total`) | 99,5% | 0,5% das requisições |
| Latência | Requisições fora de 5xx, 499 e 429 respondidas em até 300 ms (bucket `le="0.3"` de `traefik_router_request_duration_seconds`) | 99% | 1% das requisições fora de 5xx, 499 e 429 |

As regras olham só o service da API (`tasks-<namespace>-tasks-api-http@kubernetes`). O router que redireciona HTTP para HTTPS tem outro label `service`, e no dev a série dele tem 302 e 307; se entrasse na conta, cada redirecionamento contaria como resposta boa. O 499 entrou como erro depois da rodada 3 de [HPA sob carga](medicoes.md#hpa-sob-carga): o k6 registrou 41 timeouts, o Traefik registrou 499 e nenhum 5xx, e a razão de erro ficou em 0. Duas coisas continuam fora da medição. Uma conexão que cai antes de chegar ao Traefik, como os 29 EOF da mesma rodada, não aparece em métrica nenhuma dele. E o Traefik tem uma réplica: se ele cai, o prod para e os SLOs ficam sem dado, então quem avisa é o `TraefikMetricsDown`, que é `critical`, e antes dele a [sonda](#sonda-do-prod). A sonda usa HEAD, e as regras de SLO excluem `method="HEAD"`: ela não conta como visita ([ADR 0013](adr/0013-politica-de-orcamento-de-erro.md)).

De onde vêm as metas e o que acontece quando um alerta de queima dispara está na [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md).

As regras de gravação calculam as duas razões e a taxa de requisições por namespace em janelas de 5 min, 30 min, 1 h, 2 h, 6 h e 1 dia (`tasks_api:slo_errors:ratio_rate1h`, `tasks_api:slo_slow:ratio_rate5m` e assim por diante). Os alertas seguem o modelo de várias janelas e várias taxas de queima do SRE Workbook do Google:

| Alerta | Condição | Severidade |
| --- | --- | --- |
| `...BudgetBurnFast` | Queima 14,4 vezes acima do previsto em 1 h e em 5 min, ou 6 vezes em 6 h e em 30 min | `critical` |
| `...BudgetBurnSlow` | Queima 3 vezes acima do previsto em 1 dia e em 2 h | `warning` |

A latência deixa de fora os 5xx, os 499 e os 429, que já contam contra a disponibilidade. O 503 que o Traefik devolve na hora, sem pod pronto, e o 429 do rate limit, contados como requisições rápidas, fariam a latência parecer melhor justo quando o serviço recusa trabalho. O 429 conta como erro porque o limite é do host, não do cliente: quem passa dele gasta a cota de todos ([ADR 0006](adr/0006-rate-limit-global-por-host.md)). Os buckets do histograma ficam fixos em `traefik.tf` (`0.1,0.3,1.2,5.0`, os padrões do Traefik), porque a regra depende do bucket de 300 ms existir. A janela curta faz o alerta parar logo depois que o problema acaba. Cada par também exige um mínimo de 50 requisições na janela longa (na latência, 50 fora de 5xx, 499 e 429, porque a razão só olha essas), para um smoke com um 503 entre cinco chamadas não acordar ninguém. Uma falha contínua com pouco tráfego ainda dispara: com 30 requisições por hora, todas 5xx, o par de 6 h passa do piso depois de cerca de 1 h 40 min de falha, e o alerta rápido sai. O Prometheus guarda 3 dias, então o orçamento restante do mês não é calculado; os fatores de queima usam a conta de 30 dias.

O CI roda `promtool check rules` e `promtool test rules` com `tests/prometheus/tasks-api.test.yml`: 10% de 5xx no prod dispara os dois alertas de disponibilidade, 2% dispara só o lento, 0,2% não dispara, 100% de 5xx com 30 requisições por hora fica abaixo do piso aos 70 min e dispara os dois às 7 h, 50% de 5xx no dev não alerta, um terço das requisições acima de 300 ms dispara os dois de latência, 50% de 503 rápidos não escondem 10% de requisições lentas entre as outras, 20% de 499 dispara os dois de disponibilidade e nenhum de latência, 80% de 429 rápidos disparam o rápido de disponibilidade sem esconder 25% de respostas 200 lentas, e dez vezes mais 302 no router de redirecionamento não escondem 10% de 5xx nem 20% de requisições lentas. Três casos olham o tempo. Depois de 2 h a 20 req/s, os erros começam entre os minutos 120 e 121 e o alerta rápido sai no minuto 126, 6 min depois. Depois de 7 h a 20 req/s, com a janela de 6 h sem erros, a razão de 6 h fica em 1,9% e só o par de 1 h dispara, no minuto 427, 7 min depois do primeiro erro. E depois de 10 min de queda, ele some entre 25 e 35 min após a volta (o teste confere os dois limites), quando a janela de 30 min esvazia, mesmo com a razão de 1 h ainda em 17%. Para outras taxas de erro, a condição do par de 1 h fica verdadeira depois de `0,072 × 60 min ÷ taxa de erro` (4,3 min com tudo falhando, 43 min com 10%), mais o `for` de 2 min. `TraefikMetricsDown` dispara como `critical` 5 min depois que o Prometheus para de coletar o Traefik, porque sem essa coleta nenhum alerta de SLO dispara e os pods da API continuam prontos; o teste derruba o `up` do Traefik e confere o alerta. `TasksApiTargetDown` passou de `critical` para `warning`: ele indica perda de coleta da API, e a perda de tráfego já aparece nos alertas de SLO. O `loadtest/hpa.js` usa as mesmas metas como limites do k6 (`p(99)<300` e `rate<0.005` de falhas). No dashboard, o painel de 5xx lê a métrica da aplicação, e o do Traefik lê as de router.

O `tasks-api.test.yml` testa também o `TasksApiNoReplicasAvailable`, `critical` no prod e `warning` no dev, e o `TasksApiTargetDown`, que dispara só para o pod sem coleta por 2 min. Os alertas de plataforma e de backup têm testes em `tests/prometheus/homelab.test.yml`: ausência das métricas do Argo e do cert-manager por 15 min, Application fora de sync por 1 h ou degradada por 10 min (`Progressing` não conta), certificado com 19 dias de validade (com 25 não), backup sem sucesso há 26 h no namespace que já teve sucesso e no que nunca teve, job de backup falhado só nas 26 h depois do início, cópia fora do notebook com mais de 26 h ou sem a métrica por 1 h, labels de admissão ausentes por 30 min e pod em `CreateContainerError` por 10 min. Tirar da regra o filtro de 26 h do job falhado, ou o `unless` do backup que nunca teve sucesso, faz o teste falhar. O `AlloyNotDeliveringLogs` tem três casos: com o contador de envio subindo não alerta; com o `up` em 1 e o contador parado desde o minuto 30, não alerta aos 38 e aos 45 min e alerta aos 55, e depois de o envio voltar no minuto 60 não alerta aos 70; sem a série, alerta aos 11 min e não aos 9.

Medido em 14/12/2026:

- `loadtest/hpa.js` no prod, 300 req/s por 180 s: 0 erros e p99 de 299 ms no k6, com 46 iterações descartadas. No Prometheus, a janela de 5 min chegou a 3,15% de requisições acima de 300 ms; a de 1 h, com 54.488 requisições, ficou em 0,74%, dentro do orçamento de 1%. Nenhum alerta de SLO disparou. Foi uma rodada só; nas [cinco seguintes](medicoes.md#cinco-rodadas-com-o-liveness-atual), o p99 variou de 62 ms a 7,7 s e o alerta lento de latência disparou.
- Os 299 ms do k6 e os 3,15% do Traefik medem coisas diferentes. O p99 do k6 é do cliente e cobre os 180 s da fase de carga, e dizer que ele é de 299 ms equivale a dizer que cerca de 1% das requisições passou disso. Os 3,15% são o maior valor de uma janela deslizante de 5 min no servidor. A de 1 h contém a rodada inteira e fica em 0,74%, coerente com o k6. O bucket de 300 ms existe no histograma (`le="0.3"`, em `traefik.tf`) e a regra de gravação lê esse bucket sem interpolar, então interpolação não entra na diferença. Para ver o efeito da janela, a rodada 1 de 20/12 ([abaixo](medicoes.md#cinco-rodadas-em-2012-com-a-verificação-de-imagem)) passou pela mesma regra: `tasks_api:slo_slow:ratio_rate5m` chegou a 19,5% às 12:58:30 UTC, quando a janela só continha o começo da rodada, e ficou em 7,56% quando passou a conter a rodada toda. A diferença de 14/12 não foi isolada: as séries daquele dia já saíram da retenção de 3 dias, e não dá para dizer quais requisições compuseram os 3,15%.
- Primeira queda no prod, com 20 req/s: a API foi escalada a zero às 11:25:34 UTC e o `TasksApiAvailabilityBudgetBurnFast` chegou ao sink 177 s depois. A série de router do Traefik tinha sido criada às 11:21:58, 3,6 min antes, então todas as janelas, de 5 min a 1 dia, viam a mesma história curta, e esse número não mede a detecção numa série estável. O alerta rápido chegou como `resolved` com `endsAt` às 11:58:29, 29,5 min depois da volta da API, quando a queda saiu da janela de 30 min.
- Segunda queda, às 14:54:05 UTC, depois de 1 h a 20 req/s (71.981 requisições na janela de 1 h):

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

  Quem disparou foi o par de 6 h: a primeira queda ainda estava na janela de 6 h (razão de 5,6% às 14:55:30), e a de 30 min passou de 3% em 1,5 min. O par de 1 h chegou a 6,8% às 14:58:30, abaixo dos 7,2%, quando a API voltou. Então 4 min 24 s é o tempo para uma segunda queda dentro de 6 h. Numa primeira queda, com a janela de 6 h limpa, vale o caso do promtool com 7 h de tráfego: 7 min do primeiro erro ao `firing`, mais a coleta e o `group_wait` de 30 s até o receiver. Nos dois casos, o alerta da causa (`TasksApiNoReplicasAvailable`, `for: 2m`) chega antes do de SLO. O k6 contou 108.301 requisições, 5.745 delas fora de 2xx, todas na janela da queda.
- A primeira tentativa desse teste usou as métricas de service do Traefik e não disparou nada, como descrito no começo desta seção.

### Sonda do prod

O prod quase não tem visita, e os SLOs só medem o que chega ao router dele no Traefik. Uma queda sem ninguém olhando não gera erro. O blackbox exporter (`infra/terraform/probe.tf`) faz um `HEAD /ready` a cada 30 s pelo caminho do cliente: Service do Traefik, host `tasks.localhost`, HTTPS com a CA do projeto verificada. O `/ready` consulta o Postgres, então um 200 passa pelo Ingress, pela API e pelo banco. Fica de fora o load balancer do k3d, entre a 8443 do host e o Traefik.

O HEAD separa a sonda das visitas. O Traefik grava o método no label `method`, e as regras de SLO excluem `method="HEAD"`; um cliente que use HEAD também fica fora da conta. O `/ready` responde o mesmo status a GET e a HEAD, medido com 200 e 503 atrás do Traefik 3.6.13 e do 3.8.2. O painel de erros do Traefik no dashboard mostra tudo, inclusive a sonda.

O `TasksApiProbeFailing` ([runbook](runbooks/tasks-api.md#tasksapiprobefailing)) é `critical` e dispara quando menos de 65% das sondas dos últimos 5 min deram 200, por 1 min: 4 falhas em 10. Numa queda total, são 2 min e meio depois da primeira sonda com erro. Uma queda de menos de 1 min e meio não alerta, nem uma falha a cada três sondas. Se a série some, porque o exporter parou, o alerta dispara 6 min depois da última amostra. Depois que o prod volta, ele leva até uns 4 min para resolver.

A CA vem de um Certificate do cert-manager no próprio `monitoring`, o `blackbox-exporter-ca`. O Secret `homelab-ca`, no `cert-manager`, tem a chave que assina e não pode ser montado de outro namespace. O Secret novo traz o `ca.crt` junto com um certificado de 90 dias que ninguém usa, e o pod monta só o `ca.crt`. Uma CA diferente faz a sonda falhar com `x509: certificate signed by unknown authority`.

O rate limit do Traefik é por host ([Entrada](seguranca.md#entrada)): a sonda divide a cota com os clientes e gasta 1 requisição a cada 30 s, das 12.000 que cabem nesse tempo. Se o tráfego estourar o limite, ela pode receber 429, como qualquer cliente.

O `tests/probe/run.sh` apaga o Ingress do prod no `from-scratch`, espera o alerta e manda 200 visitas. O Traefik responde 404 a todas, conta no entrypoint, e o contador do router do prod não sobe: por isso nenhum alerta de SLO reage a essa queda. No fim, ou se falhar no meio, o ensaio devolve o Ingress com o `prod-sync.sh`.

Medido em 26/12/2026: sem a sonda, nenhum alerta em 243 s ([run 51900307813](https://github.com/theunrealryan/homelab-k8s/actions/runs/51900307813)). Com ela, o `TasksApiProbeFailing` disparou 153 s depois da queda e resolveu 197 s depois da volta, sem alerta de SLO disparado ou pendente ([run 51908305492](https://github.com/theunrealryan/homelab-k8s/actions/runs/51908305492), job `after`). O exporter chegou a 11 MiB nos primeiros minutos, e o request é de 32 MiB, como o do `alert-sink`.

### Seletores contra séries reais

O `promtool test rules` usa séries sintéticas, então uma regra ou um painel que consulta uma métrica ou um label que não existe passa no CI. Foi o que aconteceu com a primeira versão dos SLOs ([SLOs](#slos)). O passo `tests/signals/run.sh` do job `from-scratch` do workflow `bootstrap` cobre essa lacuna. Roda depois do smoke, com o cluster pronto. Começa com um `GET /tasks` no prod e outro no dev, porque um processo da API que reiniciou só expõe os contadores de requisição depois de atender uma, e então faz três coisas:

1. Lê todas as regras de alerta e de gravação dos arquivos YAML do repositório e todas as consultas dos dashboards em JSON, e pede ao Prometheus do cluster a árvore de cada expressão em `/api/v1/parse_query`. O endpoint é marcado como experimental na documentação, e a v3.16.0 já o tem. Os seletores saem dessa árvore, sem regex. Nos dashboards, `$__rate_interval` e as variáveis de template viram valores antes do parse: a variável `namespace` é expandida para `tasks-dev` e `tasks-prod`, e uma variável `multi`, `includeAll` ou de tipo não suportado falha o teste em vez de passar calada.
2. Consulta cada seletor distinto com `count(seletor)` no Prometheus, e cada seletor de stream do painel de logs em `/loki/api/v1/series` no Loki. A saída de cada regra de gravação também conta como seletor. Quem não acha série é consultado de novo a cada 5 s por até 100 s (`SIGNALS_WAIT_SECONDS`), porque as regras de gravação e as séries de `rate` levam alguns minutos para nascer.
3. Lista na falha o arquivo, a regra ou o painel, o seletor e um diagnóstico: métrica inexistente, ou o matcher que elimina as séries com os valores que o label tem.

Só o seletor é avaliado, não a expressão inteira. `up{job="tasks-api"} == 0` precisa que a série `up` exista, e o teste não exige que o alerta esteja disparando.

As exceções ficam em `EXEMPTIONS`, em `tests/signals/check.py`, cada uma com o motivo. Uma exceção com `label` ainda exige que a métrica exista com qualquer valor desse label. Há dois tipos. As de evento dependem de uma falha acontecer (um 5xx, um Job que falhou, um container preso): se a série aparece durante o bootstrap, o teste só registra `com série` no log, porque isso não é defeito de regra nem de painel. As estruturais descrevem um componente que o runner não tem: se os seletores passam a achar série, o teste falha, para a lista não envelhecer. Nos dois tipos, uma exceção que não corresponde mais a nenhum seletor do repositório falha o teste:

| Seletor | Tipo | Motivo |
| --- | --- | --- |
| `flask_http_request_total` com `status=~"5.."` | evento | A série só nasce na primeira resposta 5xx; o painel usa `or vector(0)` |
| `traefik_router_requests_total` com `code=~"5..\|499\|429"` | evento | Igual, para 5xx, 499 e 429 |
| `tasks_api:slo_errors:ratio_rate5m` até `...1d` | evento | A razão divide a série de erros do Traefik, que não existe sem erro |
| `argocd_app_info` com `sync_status!=` ou `health_status!~` | evento | Só existe com uma Application fora de sync ou degradada |
| `kube_pod_container_status_waiting_reason` e a de init container, com `reason="CreateContainerError"` | evento | O kube-state-metrics só emite a série enquanto um container espera |
| `kube_job_failed` com `condition="true"` | evento | O kube-state-metrics só emite a série de um Job que falhou |
| `homelab_offsite_backup_newest_dump_timestamp_seconds` | evento | Gravada por `scripts/offsite-backup.sh` no notebook; o runner não faz a cópia |
| `kube_horizontalpodautoscaler_status_current_replicas` e `..._desired_replicas` com `namespace="tasks-dev"` | estrutural | Só o overlay do prod tem HPA, então esses dois painéis do dashboard ficam vazios no dev |

Medido em 22/12/2026 (UTC), no `bootstrap` do PR que adicionou o teste e num Prometheus local:

- Na primeira execução, 50 consultas viraram 81 seletores distintos no Prometheus e 2 no Loki. Todos acharam série, menos os três do kube-state-metrics da tabela, que ainda não estavam na lista; o teste esperou os 100 s inteiros por eles e falhou com o diagnóstico `a métrica kube_job_failed não existe no Prometheus` ([run 50939596198](https://github.com/theunrealryan/homelab-k8s/actions/runs/50939596198)). Nenhuma regra ou painel estava quebrado.
- Com as 9 exceções, o mesmo teste terminou em 26 s e o job `from-scratch` em 5 min 47 s ([run 50940940638](https://github.com/theunrealryan/homelab-k8s/actions/runs/50940940638)). No run seguinte, o passo levou 62 s, com 61 s de espera pelas últimas séries, e o job 6 min 42 s ([run 50942473842](https://github.com/theunrealryan/homelab-k8s/actions/runs/50942473842)).
- Num branch descartável com três quebras de propósito (`service="tasks-api-v2"` num painel, `deploy=` no lugar de `deployment=` em `TasksApiNoReplicasAvailable` e `flask_http_requests_total` no painel de 5xx), o teste falhou com seis linhas, cada uma com arquivo, painel ou regra e seletor, como `o matcher service="tasks-api-v2" não acha série (valores existentes de service: tasks-api)` e `o matcher deploy="tasks-api" não acha série (nenhuma série tem o label deploy)` ([run 50941028327](https://github.com/theunrealryan/homelab-k8s/actions/runs/50941028327)). Uma das linhas é a exceção do `flask_http_request_total`, que ficou sem seletor porque a métrica foi renomeada.
- Com um Prometheus descartável e a consulta de série forçada a achar tudo, as sete exceções de evento registraram `com série` e só falharam as duas estruturais daquela versão (a do HPA e a da cópia do backup, hoje de evento) e uma exceção de teste sem seletor.

### Logs do Alloy ao Loki

O `AlloyNotDeliveringLogs` dispara quando `sum(rate(loki_write_sent_entries_total{job="alloy"}[10m]))` fica em zero por 10 min, ou quando a série não existe (`or vector(0)`). O contador é o de entradas que o `loki.write` entregou ([documentação do componente](https://grafana.com/docs/alloy/v1.22/reference/components/loki/loki.write/)). Ele cobre o que o `TargetDown` não cobre: o Alloy de pé, com `up` em 1, que não entrega porque o Loki caiu ou porque ele não alcança a API do Kubernetes, e o Alloy sem nenhum target (Deployment em zero réplicas, ServiceMonitor removido), em que `up` some e o `TargetDown` não tem série para dividir. O Alloy que cai com o target ainda registrado dispara os dois, e o `KubePodNotReady` depois de 15 min.

O `TargetDown` do chart (`100 * count(up == 0) / count(up) > 10` por `job`, `namespace` e `service`, `for: 10m`) cobre o Loki (`monitoring/loki`) e o policy-controller (`policy-controller-webhook-metrics`, dois targets: um fora dá 50%). Conferido com o `promtool test rules` sobre o `TargetDown` renderizado do chart 94.5.0, fora do CI: com `up` em 0 por 10 min no Loki, no Alloy e em um dos dois pods do policy-controller, os três alertas dispararam, com 100%, 100% e 50%.

### Recursos dos pods

Os requests e limites do Grafana, dos dois sidecars dele, do operator, do kube-state-metrics e do Alloy vieram do Prometheus em 22/12/2026 (UTC), com o pico de memória e o p95 de CPU de 3 dias. O request de memória fica perto do uso típico, e o limite em cerca de 2 vezes o pico no Grafana (540 MiB), nos sidecars (98 e 86) e no Alloy (120). No operator (48) e no kube-state-metrics (36), o limite de 128 MiB dá 2,7 e 3,6 vezes. Não há limite de CPU ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)).

Os valores atuais contra o uso, de todos os containers, estão em [Capacidade](capacidade.md#por-container).

### Roteamento de alertas

O Alertmanager do kube-prometheus-stack agrupa por `alertname` e `namespace`, aplica os `inhibit_rules` padrão do chart (um `critical` cala o `warning` do mesmo alerta) e mais um para os SLOs: os alertas de burn rate levam o label `slo` (`availability` ou `latency`), e o `...BudgetBurnFast` cala o `...BudgetBurnSlow` do mesmo SLO e namespace enquanto está ativo. Uma queda ainda chega como dois alertas, a causa (`TasksApiNoReplicasAvailable`) e o sintoma (`...BurnFast`), e o `...BurnSlow` pode chegar depois que o rápido resolve, como na tabela acima. Tudo vai para um único receiver, `sink`: um webhook em Python da biblioteca padrão (`infra/terraform/files/alert-sink.py`) que grava cada alerta como uma linha JSON no próprio log. Nos alertas do chart, o nome do pod, do nó ou do job afetado só aparece no campo `description`. O Loki coleta esse log como o de qualquer pod. `Watchdog` e `InfoInhibitor` vão para o receiver `null`. `TasksApiNoReplicasAvailable` é `critical` no prod e `warning` no dev, onde os alertas de SLO não valem. O receiver é um log dentro do cluster: ninguém recebe mensagem e, se o Prometheus ou o Alertmanager pararem, nada de fora percebe.

O CI valida a configuração com `amtool check-config` e testa as rotas com `amtool config routes test`: os alertas de backup e de API caem no `sink` e o `Watchdog` no `null`. No `from-scratch`, o `tests/signals/delivery.sh` manda um alerta ao Alertmanager e espera a linha dele no log do `alert-sink`: a porta do webhook ou a NetworkPolicy erradas passariam no `amtool`. Em 26/12/2026, no cluster local, levou 32 s, dos quais 30 s são o `group_wait`.

Medido em 14/12/2026 no dev, com a API escalada a zero às 10:35:38 UTC:

| Evento | Horário (UTC) | Depois do passo anterior |
| --- | --- | --- |
| `TasksApiNoReplicasAvailable` chega ao sink como `firing` | 10:38:40 | 182 s: o `for: 2m` da regra, mais a coleta e a avaliação a cada 30 s e o `group_wait` de 30 s |
| API de volta com 1 réplica | 10:38:43 | 3 s |
| O mesmo alerta chega como `resolved` | 10:43:39 | 296 s, preso no `group_interval` de 5 min |

```bash
kubectl logs deploy/alert-sink -n monitoring --context k3d-homelab
```
