# Runbook: API de tarefas

Alertas definidos em `infra/terraform/values/kube-prometheus-stack.yaml`, grupos `tasks-api-slo-alerts` e `tasks-api`; as regras de gravação ficam no grupo `tasks-api-slo`. Os comandos usam o contexto `k3d-homelab`; troque `<NS>` por `tasks-prod` ou `tasks-dev`. Os alertas deste runbook chegam ao receiver `sink`, que grava cada um como uma linha JSON no próprio log ([Roteamento de alertas](../observabilidade.md#roteamento-de-alertas)):

```bash
kubectl logs deploy/alert-sink -n monitoring --context k3d-homelab --tail=20
```

## TasksApiAvailabilityBudgetBurnFast

O prod está devolvendo 5xx, 499 ou 429 num ritmo que gasta o orçamento de 30 dias do SLO de 99,5% em 2 a 5 dias. A regra dispara depois de 2 min com mais de 7,2% de erros na última hora e nos últimos 5 min, ou mais de 3% nas últimas 6 h e nos últimos 30 min, que são 14,4 e 6 vezes o orçamento de 0,5%. A janela longa precisa ter pelo menos 50 requisições ([SLOs](../observabilidade.md#slos)). É `critical` e cala o `...BurnSlow` do mesmo SLO.

Primeiro olhar:

```bash
kubectl get deploy,pods -n tasks-prod --context k3d-homelab
kubectl get events -n tasks-prod --context k3d-homelab --sort-by=.lastTimestamp | tail -20
kubectl logs -n tasks-prod -l app.kubernetes.io/name=tasks-api -c api --prefix --tail=50 --context k3d-homelab
```

No Grafana, o dashboard da API mostra a taxa de 5xx da aplicação, os 5xx, 499 e 429 do Traefik por código e a latência por rota. Se só o Traefik tem 5xx, as requisições nem chegam à API (nenhum pod pronto no Service). A taxa de erro dos últimos 5 min diz se a queda continua:

```bash
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'tasks_api:slo_errors:ratio_rate5m{namespace="tasks-prod"}'
```

Uma razão `NaN` quer dizer que a janela não teve nenhuma requisição.

Causas já vistas:

| Sintoma | Causa | O que fazer |
| --- | --- | --- |
| Nenhum pod pronto, Traefik responde 503 | Postgres fora (o `/ready` consulta o banco, e em uns 15 s, com 3 falhas a cada 5 s, o readiness tira todos os pods do Service), Deployment a zero, pods em `CreateContainerError` depois de reiniciar o host, ou imagem negada pelo policy-controller | Postgres: `kubectl get pod postgres-0 -n tasks-prod` e os logs dele. Deployment a zero: escalar de volta (abaixo). Pods presos depois do reinício: `scripts/post-reboot.sh`. Imagem negada: o evento do ReplicaSet (abaixo) e `gh attestation verify` |
| API responde 503 com pods prontos | Postgres caindo, nos segundos antes de o readiness tirar os pods; a API devolve 503 sem detalhe quando o banco falha | `kubectl get pod postgres-0 -n tasks-prod`, logs do Postgres |
| 429 no painel de respostas do Traefik | Tráfego acima do rate limit de 400 req/s com *burst* de 200 por host ([ADR 0006](../adr/0006-rate-limit-global-por-host.md)); o limite é do host, então todos os clientes recebem 429 | Ver se há um teste de carga registrado (queima planejada pela ADR 0013). O 429 sai do Traefik e não chega à API, e o Traefik do K3s roda sem log de acesso. O limite fica em `k8s/base/api-ratelimit.yaml` |
| Pods novos em `CreateContainerConfigError` com `secret "postgres-api" not found` nos eventos | O Secret `postgres-api`, que o Terraform cria, não existe no namespace. O `maxUnavailable: 0` mantém os pods antigos e o rollout fica parado | `kubectl get secret postgres-api -n <NS> --context k3d-homelab`. Se faltar, `terraform apply` em `infra/terraform`, depois `bash scripts/app-role.sh <NS>` |
| Pods novos sem ficar prontos, `/ready` em 503 e erro de autenticação do `tasks_app` nos logs da API | O papel `tasks_app` não existe (volume novo, ou restore sem o `app-role.sh`) ou a senha dele no banco difere da do Secret `postgres-api` | `bash scripts/app-role.sh <NS>`. O log do `postgres-0` diz `role "tasks_app" does not exist` quando é o papel que falta. Depois, `kubectl rollout restart deployment/tasks-api -n <NS> --context k3d-homelab` se os pods antigos também perderam a conexão |
| `permission denied for table` nos logs da API, com o `/ready` em 200 | Tabela criada por outro papel que não `tasks` (por exemplo um `pg_restore` como `postgres`) não herda os `GRANT` do `tasks_app` | `bash scripts/app-role.sh <NS>`, que concede de novo nas tabelas existentes e nas sequências |
| 5xx logo depois de um sync | Versão nova com erro | Sincronizar o Application na revisão anterior da `main` com o comando da seção [Argo CD](../entrega.md#argo-cd) ([Promover de dev para prod](../entrega.md#promover-de-dev-para-prod)); no ensaio, 88 s até o rollout terminar, sem requisição perdida. Depois, o PR que reverte `newTag` e `digest`, para a `main` voltar a descrever o que roda |

Para o Deployment a zero e para a imagem negada:

```bash
kubectl scale deploy/tasks-api -n tasks-prod --replicas=2 --context k3d-homelab
kubectl get events -n tasks-prod --field-selector involvedObject.kind=ReplicaSet,type=Warning --context k3d-homelab
```

Com o Deployment a zero, o HPA para de ajustar as réplicas até alguém escalar de novo. O `restore.sh` também recusa rodar com o Deployment a zero (uma execução anterior pode ter morrido sem devolver as réplicas); depois de escalar, ou com `REPLICAS=<n>`, ele segue. Uma imagem negada aparece como `FailedCreate`, com o motivo do policy-controller, por exemplo `no matching CertificateIdentity found` ([Verificação de imagem](../entrega.md#verificação-de-imagem)).

O alerta some quando nenhum dos dois pares vale mais. A janela de 5 min do par de 1 h limpa 5 min depois da volta. Se o par de 6 h também ficou verdadeiro (queda longa, ou outra queda nas últimas 6 h), o alerta só some quando a janela de 30 min limpa, uns 30 min depois da volta: nas duas quedas medidas no prod, 29,5 min.

## TasksApiAvailabilityBudgetBurnSlow

Taxa de 5xx, 499 e 429 que, mantida, gasta 10% do orçamento de 30 dias por dia: mais de 1,5% no último dia e nas últimas 2 h, por 15 min, com pelo menos 50 requisições no dia. É `warning`: não pede ação imediata. Compare no dashboard a taxa de 5xx da aplicação com a do Traefik e os logs da API no mesmo período. As duas janelas mostram se a taxa continua acima do limiar:

```bash
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 '{__name__=~"tasks_api:slo_errors:ratio_rate(1d|2h)", namespace="tasks-prod"}'
```

Se o `...BurnFast` disparar junto, siga o runbook dele.

## TasksApiLatencyBudgetBurnFast

As requisições acima de 300 ms, fora as respostas 5xx, 499 e 429, estão gastando o orçamento de 30 dias do SLO (1% acima de 300 ms) em 2 a 5 dias. A regra dispara depois de 2 min com mais de 14,4% de requisições lentas na última hora e nos últimos 5 min, ou mais de 6% nas últimas 6 h e nos últimos 30 min, com pelo menos 50 requisições na janela longa. É `critical` e cala o `...BurnSlow` do mesmo SLO.

Primeiro olhar:

```bash
kubectl get hpa -n tasks-prod --context k3d-homelab
kubectl top pods -n tasks-prod --context k3d-homelab
kubectl top nodes --context k3d-homelab
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'tasks_api:slo_slow:ratio_rate5m{namespace="tasks-prod"}'
```

Causas já vistas: carga acima do que 4 réplicas aguentam (o HPA chega ao máximo e a fila cresce antes do Flask, como em [HPA sob carga](../medicoes.md#hpa-sob-carga)) e CPU do host disputada com o dev ou com outros processos do notebook. O `tasks-dev` tem `ResourceQuota`; um teste de carga lá ainda divide os mesmos núcleos.

## TasksApiLatencyBudgetBurnSlow

Mesma métrica do anterior, no ritmo de 3 vezes o previsto: mais de 3% de requisições lentas no último dia e nas últimas 2 h, por 15 min, com pelo menos 50 requisições no dia. É `warning`. Compare o p95 no servidor (histograma do Flask) com o do Traefik: se só o do Traefik subiu, a espera está antes da aplicação. As duas janelas:

```bash
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 '{__name__=~"tasks_api:slo_slow:ratio_rate(1d|2h)", namespace="tasks-prod"}'
```

## TasksApiNoReplicasAvailable

O Deployment `tasks-api` está sem réplica disponível há 2 min. `critical` no prod, `warning` no dev.

```bash
kubectl describe deploy tasks-api -n <NS> --context k3d-homelab
kubectl get pods -n <NS> --context k3d-homelab -l app.kubernetes.io/name=tasks-api
```

Se os pods estão em `CreateContainerError` depois de reiniciar o host, rode `bash scripts/post-reboot.sh`. Se o init container `migrate` falha, o Postgres não está pronto ou a migração quebrou: veja `kubectl logs <POD> -c migrate -n <NS> --context k3d-homelab`. A readiness depende do banco, então uma falha do Postgres tira todas as réplicas do Service ao mesmo tempo.

## TasksApiTargetDown

O Prometheus não consegue coletar `/metrics` de um pod da API. É `warning`: a perda de tráfego aparece nos alertas de SLO, que vêm do Traefik. Confira a NetworkPolicy `tasks-api` (a porta de métricas só aceita o Prometheus) e o ServiceMonitor no namespace:

```bash
kubectl get servicemonitor,networkpolicy tasks-api -n <NS> --context k3d-homelab
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'up{job="tasks-api"}'
```

## TraefikMetricsDown

O Prometheus não coleta o Traefik há 5 min. O Traefik tem uma réplica, o padrão do K3s, e todo o tráfego externo e a medição dos SLOs passam por ele. Se ele caiu, o prod parou de responder, nenhum alerta de SLO dispara por falta de dado e os pods da API continuam prontos, então o `TasksApiNoReplicasAvailable` também fica quieto. Se ele responde, só a coleta falhou:

```bash
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: tasks.localhost' https://127.0.0.1:8443/health
```

Para ver o pod e a coleta:

```bash
kubectl get pods -n kube-system --context k3d-homelab -l app.kubernetes.io/name=traefik
kubectl describe pod -n kube-system --context k3d-homelab -l app.kubernetes.io/name=traefik
kubectl logs deploy/traefik -n kube-system --context k3d-homelab --tail=50
kubectl get podmonitor traefik -n monitoring --context k3d-homelab
```

Depois de mudar o `HelmChartConfig` em `infra/terraform/traefik.tf`, o K3s reinstala o Traefik; espere o pod novo ficar pronto.
