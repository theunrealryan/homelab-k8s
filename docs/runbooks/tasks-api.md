# Runbook: API de tarefas

Alertas definidos em `infra/terraform/values/kube-prometheus-stack.yaml`, grupos `tasks-api-slo-alerts` e `tasks-api`; as regras de gravação ficam no grupo `tasks-api-slo`. Os comandos usam o contexto `k3d-homelab`; troque `<NS>` por `tasks-prod` ou `tasks-dev`.

## TasksApiAvailabilityBudgetBurnFast

O prod está devolvendo 5xx, 499 ou 429 num ritmo que gasta o orçamento de 30 dias do SLO de 99,5% em 2 a 5 dias. É `critical` e cala o `...BurnSlow` do mesmo SLO.

Primeiro olhar:

```bash
kubectl get deploy,pods -n tasks-prod --context k3d-homelab
kubectl get events -n tasks-prod --context k3d-homelab --sort-by=.lastTimestamp | tail -20
kubectl logs deploy/tasks-api -n tasks-prod --context k3d-homelab --tail=100
```

No Grafana, o dashboard da API mostra a taxa de 5xx da aplicação, os 5xx, 499 e 429 do Traefik por código e a latência por rota. Se só o Traefik tem 5xx, as requisições nem chegam à API (nenhum pod pronto no Service). No Prometheus, `tasks_api:slo_errors:ratio_rate5m{namespace="tasks-prod"}` diz se a queda continua.

Causas já vistas:

| Sintoma | Causa | O que fazer |
| --- | --- | --- |
| Nenhum pod pronto, Traefik responde 503 | Postgres fora (o `/ready` consulta o banco, e em uns 15 s, com 3 falhas a cada 5 s, o readiness tira todos os pods do Service), Deployment a zero, pods em `CreateContainerError` depois de reiniciar o host, ou imagem negada pelo policy-controller | `kubectl get pod postgres-0 -n tasks-prod` e os logs do Postgres; `kubectl scale`, `scripts/post-reboot.sh`, ou conferir a atestação da imagem (`gh attestation verify`) |
| API responde 503 com pods prontos | Postgres caindo, nos segundos antes de o readiness tirar os pods; a API devolve 503 sem detalhe quando o banco falha | `kubectl get pod postgres-0 -n tasks-prod`, logs do Postgres |
| 429 no painel de respostas do Traefik | Tráfego acima do rate limit de 400 req/s com *burst* de 200 por host ([ADR 0006](../adr/0006-rate-limit-global-por-host.md)); o limite é do host, então todos os clientes recebem 429 | Ver se há um teste de carga registrado (queima planejada pela ADR 0013). O 429 sai do Traefik e não chega à API, e o Traefik do K3s roda sem log de acesso. O limite fica em `k8s/base/api-ratelimit.yaml` |
| 5xx logo depois de um sync | Versão nova com erro | Sincronizar o Application na revisão anterior da `main` ([Promover de dev para prod](../../README.md#promover-de-dev-para-prod)); no ensaio, 88 s até o rollout terminar, sem requisição perdida. Depois, o PR que reverte `newTag` e `digest`, para a `main` voltar a descrever o que roda |

O alerta some quando nenhum dos dois pares vale mais. A janela de 5 min do par de 1 h limpa 5 min depois da volta. Se o par de 6 h também ficou verdadeiro (queda longa, ou outra queda nas últimas 6 h), o alerta só some quando a janela de 30 min limpa, uns 30 min depois da volta: nas duas quedas medidas no prod, 29,5 min.

## TasksApiAvailabilityBudgetBurnSlow

Taxa de 5xx, 499 e 429 que, mantida, gasta 10% do orçamento de 30 dias por dia. É `warning`: não pede ação imediata. Compare no dashboard a taxa de 5xx da aplicação com a do Traefik e os logs da API no mesmo período. Se o `...BurnFast` disparar junto, siga o runbook dele.

## TasksApiLatencyBudgetBurnFast

Mais de 1% das requisições fora de 5xx, 499 e 429 passam de 300 ms, num ritmo que gasta o orçamento de 30 dias em 2 a 5 dias.

Primeiro olhar:

```bash
kubectl get hpa -n tasks-prod --context k3d-homelab
kubectl top pods -n tasks-prod --context k3d-homelab
kubectl top nodes --context k3d-homelab
```

Causas já vistas: carga acima do que 4 réplicas aguentam (o HPA chega ao máximo e a fila cresce antes do Flask, como na seção "HPA sob carga" do README) e CPU do host disputada com o dev ou com outros processos do notebook. O `tasks-dev` tem `ResourceQuota`; um teste de carga lá ainda divide os mesmos núcleos.

## TasksApiLatencyBudgetBurnSlow

Mesma métrica do anterior, ritmo de 3 vezes o previsto em 1 dia. É `warning`. Compare o p95 no servidor (histograma do Flask) com o do Traefik: se só o do Traefik subiu, a espera está antes da aplicação.

## TasksApiNoReplicasAvailable

O Deployment `tasks-api` está sem réplica disponível há 2 min. `critical` no prod, `warning` no dev.

```bash
kubectl describe deploy tasks-api -n <NS> --context k3d-homelab
kubectl get pods -n <NS> --context k3d-homelab -l app.kubernetes.io/name=tasks-api
```

Se os pods estão em `CreateContainerError` depois de reiniciar o host, rode `bash scripts/post-reboot.sh`. Se o init container `migrate` falha, o Postgres não está pronto ou a migração quebrou: veja `kubectl logs <POD> -c migrate`. A readiness depende do banco, então uma falha do Postgres tira todas as réplicas do Service ao mesmo tempo.

## TasksApiTargetDown

O Prometheus não consegue coletar `/metrics` de um pod da API. É `warning`: a perda de tráfego aparece nos alertas de SLO, que vêm do Traefik. Confira a NetworkPolicy `tasks-api` (a porta de métricas só aceita o Prometheus) e o ServiceMonitor no namespace.

## TraefikMetricsDown

O Prometheus não coleta o Traefik há 5 min. O Traefik tem uma réplica, o padrão do K3s, e todo o tráfego externo e a medição dos SLOs passam por ele. Se ele caiu, o prod parou de responder, nenhum alerta de SLO dispara por falta de dado e os pods da API continuam prontos, então o `TasksApiNoReplicasAvailable` também fica quieto. Se ele responde, só a coleta falhou:

```bash
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: tasks.localhost' https://127.0.0.1:8443/health
```

Para ver o pod e a coleta:

```bash
kubectl get pods -n kube-system --context k3d-homelab -l app.kubernetes.io/name=traefik
kubectl get podmonitor traefik -n monitoring --context k3d-homelab
```

Depois de mudar o `HelmChartConfig` em `infra/terraform/traefik.tf`, o K3s reinstala o Traefik; espere o pod novo ficar pronto.
