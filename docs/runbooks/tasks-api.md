# Runbook: API de tarefas

Alertas definidos em `infra/terraform/values/kube-prometheus-stack.yaml`, grupos `tasks-api-slo-alerts` e `tasks-api`; as regras de gravação ficam no grupo `tasks-api-slo`. Os comandos usam o contexto `k3d-homelab`; troque `<NS>` por `tasks-prod` ou `tasks-dev`. Os alertas deste runbook chegam ao receiver `sink`, que grava cada um como uma linha JSON no próprio log, com o link da seção certa em `runbook_url` ([Roteamento de alertas](../observabilidade.md#roteamento-de-alertas)):

```bash
kubectl logs deploy/alert-sink -n monitoring --context k3d-homelab --tail=20
```

## TasksApiAvailabilityBudgetBurnFast

O prod está devolvendo 5xx, 499 ou 429 num ritmo que gasta o orçamento de 30 dias do SLO de 99,5% em 2 a 5 dias. A regra dispara depois de 2 min com mais de 7,2% de erros na última hora e nos últimos 5 min, ou mais de 3% nas últimas 6 h e nos últimos 30 min, que são 14,4 e 6 vezes o orçamento de 0,5%. A janela longa precisa ter pelo menos 50 requisições ([SLOs](../observabilidade.md#slos)). É `critical` e cala o `...BurnSlow` do mesmo SLO.

Primeiro olhar:

```bash
kubectl get deploy,pods -n tasks-prod --context k3d-homelab
kubectl get events -n tasks-prod --context k3d-homelab --sort-by=.lastTimestamp | tail -20
kubectl logs -n tasks-prod -l app.kubernetes.io/name=tasks-api -c api --prefix --since=15m --tail=-1 --context k3d-homelab | grep -vE '(GET|HEAD) /ready' | tail -50
```

No Grafana, o dashboard da API mostra no topo os dois SLOs em 1 h e em 6 h, com os limites do alerta rápido, e abaixo a taxa de 5xx da aplicação, os 5xx, 499 e 429 do Traefik por código e a latência por rota. Se só o Traefik tem 5xx, as requisições nem chegam à API (nenhum pod pronto no Service). A taxa de erro dos últimos 5 min diz se a queda continua:

```bash
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'tasks_api:slo_errors:ratio_rate5m{namespace="tasks-prod"}'
```

Uma razão `NaN` quer dizer que a janela não teve nenhuma requisição. Resposta vazia quer dizer que não houve nenhum 5xx, 499 ou 429 desde que o Traefik subiu, ou que ele não está sendo coletado ([TraefikMetricsDown](#traefikmetricsdown)).

Causas já vistas:

| Sintoma | Causa | O que fazer |
| --- | --- | --- |
| Nenhum pod pronto, Traefik responde 503 | Postgres fora (o `/ready` consulta o banco, e em uns 15 s, com 3 falhas a cada 5 s, o readiness tira todos os pods do Service), Deployment a zero, pods em `CreateContainerError` depois de reiniciar o host, ou imagem negada pelo policy-controller | Postgres: `kubectl get pod postgres-0 -n tasks-prod --context k3d-homelab` e os logs dele. Deployment a zero: escalar de volta (abaixo). Pods presos depois do reinício: `scripts/post-reboot.sh`. Imagem negada: o evento do ReplicaSet (abaixo) e `gh attestation verify` |
| API responde 503 com pods prontos | Postgres caindo, nos segundos antes de o readiness tirar os pods; a API devolve 503 sem detalhe quando o banco falha | `kubectl get pod postgres-0 -n tasks-prod --context k3d-homelab`, logs do Postgres |
| 429 no painel de respostas do Traefik | Tráfego acima do rate limit de 400 req/s com *burst* de 200 por host ([ADR 0006](../adr/0006-rate-limit-global-por-host.md)); o limite é do host, então todos os clientes recebem 429 | Ver se há um teste de carga registrado (queima planejada pela ADR 0013). O 429 sai do Traefik e não chega à API; o [log de acesso](#qual-requisição-falhou) diz de que rota ele veio. O limite fica em `k8s/base/api-ratelimit.yaml` |
| 499 no painel de respostas do Traefik | O cliente desistiu antes da resposta, ou abriu um `POST` ou `PUT` e não terminou de enviar o corpo ([Entrada](../seguranca.md#entrada)). Com pouco tráfego, poucos deles bastam: a regra só pede 50 requisições na janela | Ver no painel de latência se a API está lenta, o que faz o cliente desistir. Se ela responde rápido, a causa está em quem chama: procurar um script ou teste que abre conexões e não termina o envio |
| 500 ou 504 no painel de respostas do Traefik, com a API sem 5xx | Um nó morreu com uma réplica da API, e o Traefik tenta o pod dele até o nó ficar `NotReady`, em cerca de 50 s. O 504 é a requisição em que as 4 tentativas do `retry` caíram no pod morto. O 500 é o cliente que desistiu durante uma tentativa; sem o `retry` seria um 499, e no Traefik 3.8.1 vira 200. Uma conexão que o Traefik já tinha aberta com o nó morto não é tentada de novo, porque a requisição pode ter chegado: ela espera até o cliente desistir | `kubectl get nodes --context k3d-homelab`. O tráfego volta sozinho; para o nó, [Perda de um nó](../medicoes.md#perda-de-um-nó) |
| Pods novos em `CreateContainerConfigError` com `secret "postgres-api" not found` nos eventos | O Secret `postgres-api`, que o Terraform cria, não existe no namespace. O `maxUnavailable: 0` mantém os pods antigos e o rollout fica parado | `kubectl get secret postgres-api -n <NS> --context k3d-homelab`. Se faltar, `terraform apply` em `infra/terraform`, depois `bash scripts/app-role.sh <NS>` |
| Pods novos sem ficar prontos, `/ready` em 503 e erro de autenticação do `tasks_app` nos logs da API | O papel `tasks_app` não existe (volume novo, ou restore sem o `app-role.sh`) ou a senha dele no banco difere da do Secret `postgres-api` | `bash scripts/app-role.sh <NS>`. O log do `postgres-0` diz `role "tasks_app" does not exist` quando é o papel que falta. Depois, `kubectl rollout restart deployment/tasks-api -n <NS> --context k3d-homelab` se os pods antigos também perderam a conexão |
| `permission denied for table` nos logs da API, com o `/ready` em 200 | Tabela criada por outro papel que não `tasks` (por exemplo um `pg_restore` como `postgres`) não herda os `GRANT` do `tasks_app` | `bash scripts/app-role.sh <NS>`, que concede de novo nas tabelas existentes e nas sequências |
| 5xx logo depois de um sync | Versão nova com erro | [Volta para a revisão anterior](#volta-para-a-revisão-anterior). Se há um sync em curso, [Volta com um sync preso](#volta-com-um-sync-preso). No ensaio com a API, 88 s até o rollout terminar, sem requisição perdida. Depois, o PR que reverte `newTag` e `digest`, para a `main` voltar a descrever o que roda |

Para o Deployment a zero e para a imagem negada:

```bash
kubectl scale deploy/tasks-api -n tasks-prod --replicas=2 --context k3d-homelab
kubectl get events -n tasks-prod --field-selector involvedObject.kind=ReplicaSet,type=Warning --context k3d-homelab
```

Com o Deployment a zero, o HPA para de ajustar as réplicas até alguém escalar de novo. O `restore.sh` também recusa rodar com o Deployment a zero (uma execução anterior pode ter morrido sem devolver as réplicas); depois de escalar, ou com `REPLICAS=<n>`, ele segue. Uma imagem negada aparece como `FailedCreate`, com o motivo do policy-controller, por exemplo `no matching CertificateIdentity found` ([Verificação de imagem](../entrega.md#verificação-de-imagem)).

O alerta some quando nenhum dos dois pares vale mais. A janela de 5 min do par de 1 h limpa 5 min depois da volta. Se o par de 6 h também ficou verdadeiro (queda longa, ou outra queda nas últimas 6 h), o alerta só some quando a janela de 30 min limpa, uns 30 min depois da volta: nas duas quedas medidas no prod, 29,5 min.

### Qual requisição falhou

O Traefik registra em JSON cada resposta 429, 499 ou 5xx, e as que levaram 300 ms ou mais, o limite do SLO de latência. No Grafana, em Explore, com o Loki:

```logql
{namespace="kube-system", container="traefik"} |= `DownstreamStatus` | json
  | RequestHost="tasks.localhost"
  | line_format "{{.DownstreamStatus}} {{.RequestMethod}} {{.RequestPath}} {{.ServiceURL}} {{.Duration}}"
```

`Duration` está em nanossegundos. `ServiceURL` é o último pod que o Traefik tentou; vazio, ele não tentou nenhum. Um 200 de 1 s ou mais pode ser o `retry` depois de um pod sem resposta: o campo `RetryAttempts` veio `0` até nesse caso, no Traefik 3.6.13 e no 3.8.1.

### Volta para a revisão anterior

O commit anterior da `main` pode ter o mesmo overlay do prod, e voltar para ele não muda nada. Escolha pelo histórico do Application, que só grava sync bem-sucedido, do mais antigo para o mais novo:

```bash
kubectl get application tasks-prod -n argocd --context k3d-homelab \
  -o jsonpath='{range .status.history[*]}{.deployedAt} {.revision}{"\n"}{end}'
```

| Sync da versão com defeito | Revisão com defeito | Revisão da volta |
| --- | --- | --- |
| Terminou com sucesso | Última entrada | Penúltima entrada |
| Está preso ou falhou | Não entra na lista; é o `rev=` que o `prod-sync.sh` mostra | Última entrada |

Pule toda revisão que já foi abandonada por defeito: uma volta também entra no histórico. Com A, B (com defeito) e A na lista, e o 5xx continuando, a penúltima entrada é B. Nesse caso, siga para antes da primeira entrada de A. O PR que reverteu a promoção diz qual revisão foi abandonada.

Antes de voltar, confira que os manifests do prod mudam entre as duas. Se o comando não listar nada, use a entrada anterior:

```bash
git fetch origin
git diff --stat <SHA da volta> <SHA com defeito> -- k8s/ ':!k8s/overlays/dev' ':!k8s/components/wal-archive'
```

Depois, sincronize:

```bash
bash scripts/prod-sync.sh <SHA da volta>
```

Se a volta remove algum recurso, o script lista e para antes do sync. Confira a lista e rode de novo com `--prune`.

### Volta com um sync preso

Um sync que quebra o Postgres não termina sozinho e impede a volta. Escolha a [revisão da volta](#volta-para-a-revisão-anterior) e veja o que está em curso. O script recusa e mostra a revisão, o recurso que segura a operação e o início dela:

```bash
bash scripts/prod-sync.sh <SHA da volta>
```

Confira que é essa a operação que você quer encerrar. O início dela vai no `--terminate`; se outra operação tiver começado nesse meio-tempo, o script recusa:

```bash
bash scripts/prod-sync.sh <SHA da volta> --terminate=<início>
```

Se o script avisar que o `postgres-0` quebrado não é trocado sozinho, apague o pod em outro terminal, sem interromper o script. Se ele disser para não apagar, o PVC `data-postgres-0` está marcado para remoção e só esse pod o mantém: siga o [runbook de backup](backup.md#pvc-do-prod-apagado) antes de mexer no pod.

```bash
kubectl delete pod postgres-0 -n tasks-prod --context k3d-homelab
```

Se o script parar na lista do prune, a operação antiga já foi encerrada. Confira a lista e rode sem o `--terminate`, que agora seria recusado:

```bash
bash scripts/prod-sync.sh <SHA da volta> --prune
```

O script termina com `Succeeded` no SHA pedido. No ensaio, foram 47 s do `--terminate` ao `/ready` em 200, com as mesmas tarefas de antes ([Entrega](../entrega.md#voltar-com-um-sync-preso)).

## TasksApiAvailabilityBudgetBurnSlow

Taxa de 5xx, 499 e 429 que, mantida, gasta 10% do orçamento de 30 dias por dia: mais de 1,5% no último dia e nas últimas 2 h, por 15 min, com pelo menos 50 requisições no dia. É `warning`: não pede ação imediata. Compare no dashboard a taxa de 5xx da aplicação com a do Traefik e os logs da API no mesmo período. As duas janelas mostram se a taxa continua acima do limiar, e uma janela sem nenhum erro não aparece na resposta:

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

## TasksApiProbeFailing

Pelo menos 4 das últimas 10 sondas do blackbox exporter, uma a cada 30 s, não receberam 200 do `HEAD /ready` do `tasks-prod`. Ele entra pelo Service do Traefik, com o host `tasks.localhost` e a CA do projeto verificada. É `critical`: ou o prod parou de responder, de vez ou de forma intermitente, ou a própria sonda parou. O alerta de SLO não substitui este, porque uma requisição que não chega ao router do prod não conta como erro ([Sonda do prod](../observabilidade.md#sonda-do-prod)).

```bash
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: tasks.localhost' https://127.0.0.1:8443/ready
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 '{__name__=~"up|probe_success|probe_http_status_code",job="monitoring/prod-probe"}'
```

| `curl` | Sonda | O que olhar |
| --- | --- | --- |
| 503 | `probe_http_status_code` 503 | A API ou o Postgres: veja [TasksApiAvailabilityBudgetBurnFast](#tasksapiavailabilitybudgetburnfast), que só dispara com visitas |
| 404 | `probe_http_status_code` 0: sem o Ingress, o Traefik serve o certificado padrão dele e a verificação falha | O Ingress sumiu. `kubectl get ingress,middleware -n tasks-prod --context k3d-homelab` mostra o que falta, e `bash scripts/prod-sync.sh <SHA no ar>` devolve |
| 404 | `probe_http_status_code` 404 | O Ingress cita um Middleware que não existe, ou a API não tem o `/ready`. Mesmo comando |
| 000 | `probe_http_status_code` 0 | O Traefik: [TraefikMetricsDown](#traefikmetricsdown) |
| 200 | `probe_success` 0 | O certificado: `kubectl get certificate -n tasks-prod --context k3d-homelab` e `kubectl get certificate blackbox-exporter-ca -n monitoring --context k3d-homelab`. O `curl` com `-k` não o confere |
| 200 | Nenhuma série, ou só `up` em 0 | A sonda parou: `kubectl get pods -n monitoring -l app.kubernetes.io/name=blackbox-exporter --context k3d-homelab`. O prod está no ar |

O SHA no ar é a última entrada do histórico do Application ([Volta para a revisão anterior](#volta-para-a-revisão-anterior)). Para ver o motivo de uma sonda que falha:

```bash
kubectl port-forward deploy/blackbox-exporter -n monitoring --context k3d-homelab 9115:9115
```

Em outro terminal:

```bash
curl -s 'http://127.0.0.1:9115/probe?module=prod_ready&target=https://traefik.kube-system.svc/ready&debug=true'
```

Se o `curl` e a sonda dão 200 agora, a falha é intermitente ou acabou de passar. `probe_success{job="monitoring/prod-probe"}[10m]` na mesma consulta mostra cada sonda.

O alerta resolve quando 7 das últimas 10 sondas dão 200, até uns 4 min depois da volta. Enquanto isso, o `slo-gate.sh` recusa promoção sem `SLO_GATE_REASON`.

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

Depois de mudar o `HelmChartConfig` em `infra/terraform/traefik.tf`, o K3s reinstala o Traefik; espere o pod novo ficar pronto. Em 6 trocas do modo de RBAC no CI ([run 51861221610](https://github.com/theunrealryan/homelab-k8s/actions/runs/51861221610)), o pod novo ficou pronto em 12 a 31 s, e a entrada passou de 0 a 11 s sem responder. Depois, `bash tests/ingress/routes.sh` confere as rotas e o status dos Ingress.

## Rotação da senha do tasks_app

Procedimento planejado, sem alerta. A senha nasce no Terraform, no Secret `postgres-api` ([ADR 0007](../adr/0007-senhas-do-postgres-pelo-terraform-write-only.md), [ADR 0018](../adr/0018-api-com-papel-so-dml.md)), e o banco só a recebe quando o `app-role.sh` roda. O ensaio `tests/rotation/run.sh` exercita a ordem abaixo no `tasks-dev` do job `from-scratch` do workflow `bootstrap`, com carga: um `GET /ready` a cada 100 ms e 3 clientes de `POST /tasks` a cada 200 ms.

1. Subir o número do namespace em `postgres_api_password_revisions` (`infra/terraform/variables.tf`), abrir o PR e, depois do merge, rodar `plan` e `apply` em `infra/terraform`. O plano tem de mudar só `kubernetes_secret_v1.postgres_api["<NS>"]`. Anotar a `resourceVersion` do Secret `postgres-api` antes do `apply` e conferir que mudou: se o `apply` falhar no meio, o passo 4 passa com a senha antiga ([Troca de senha](platform.md#troca-de-senha)).
2. `bash scripts/app-role.sh <NS>`, logo depois do `apply`.
3. `kubectl rollout restart deployment/tasks-api -n <NS> --context k3d-homelab`, logo depois do passo 2, e `kubectl rollout status deployment/tasks-api -n <NS> --context k3d-homelab --timeout=180s`.
4. Conferir sem imprimir a senha: o valor sai do Secret e entra no `psql` por stdin, conectando pelo IP do pod para cair na regra `scram-sha-256` do `pg_hba.conf`.

```bash
kubectl get secret postgres-api -n <NS> --context k3d-homelab -o go-template='{{index .data "password" | base64decode}}' |
  kubectl exec -i -n <NS> postgres-0 --context k3d-homelab -- sh -c 'read -r p || true; PGPASSWORD="$p" psql -X -h "$(hostname -i)" -U tasks_app -d tasks -tAc "select current_user"'
kubectl exec -n <NS> postgres-0 --context k3d-homelab -- psql -X -U postgres -d tasks -tAc "select client_addr, count(*) from pg_stat_activity where usename = 'tasks_app' group by 1"
kubectl get pods -n <NS> --context k3d-homelab -l app.kubernetes.io/name=tasks-api -o wide
```

A primeira consulta tem de devolver `tasks_app`, e os `client_addr` da segunda têm de ser só IPs de pods da API que o `get pods` lista, sem o pod antigo. Para provar que a senha antiga foi recusada, a antiga tem de ser guardada antes do `apply`, porque o Secret a perde; o ensaio a mantém numa variável do shell.

Medido no run 50960145219 (runner do GitHub, 1 réplica no dev, API na imagem `sha-dbd5712`, anterior ao `reconnect_timeout` de 1 s do pool):

| Passo | Duração |
| --- | --- |
| `terraform plan` e `apply` (com refresh) | 7,5 s |
| `app-role.sh` | 0,4 s |
| `rollout restart` até o Deployment disponível | 4,8 s |
| Ensaio inteiro, duas rotações | 50 s |

As duas rotações do run (a segunda é o pior caso, abaixo) terminaram com a senha nova conectando como `tasks_app`, a antiga recusada com `password authentication failed`, as conexões do `tasks_app` só no pod novo, 255 e 149 gravações confirmadas com 201 todas presentes no banco, e as 3 tarefas anteriores intactas.

As duas janelas da ordem:

| Intervalo | Estado | O que acontece |
| --- | --- | --- |
| Entre o `apply` e o `app-role.sh` | Secret novo, banco com a senha antiga | Pod criado nesse intervalo (reinício, HPA) lê a senha nova, não autentica e o `/ready` responde 503. Os pods antigos seguem nas conexões que já têm; com `maxUnavailable: 0` o Service não perde réplica |
| Entre o `app-role.sh` e o pod novo pronto | Banco novo, pods antigos com a senha antiga no ambiente | O `ALTER ROLE` não derruba sessões, então o pod antigo serve enquanto o pool tem conexões abertas. Se ele precisar abrir uma (sessão derrubada, reinício do Postgres, `max_lifetime` de 1 h do pool do `psycopg_pool`), a conexão falha e o `/ready` responde 503 até o pod novo ficar pronto |

Sem forçar reconexão, a primeira rotação do run teve 0 falhas em 160 respostas de `/ready` e em 255 `POST /tasks`; com 8 clientes saturando o pool, run 50953978898, também foram 0 falhas em ambas as ordens. No pior caso, o ensaio derruba as sessões do pod antigo logo depois do `app-role.sh`: `/ready` ficou 4,2 s sem 200 (3 falhas em 97 respostas; de 3,36 s a 5,25 s nas 7 medições com sessões derrubadas, a última no run 50961968320, já com a `main` que traz o `reconnect_timeout` de 1 s no código, mas ainda com a imagem promovida), e os `POST /tasks` tiveram 6 falhas, com a maior janela entre 0,4 s e 6,4 s (cada falha espera até 3 s do `curl`). O limite do ensaio é 10 s.

Reiniciar a API antes do `app-role.sh` não encurta o pior caso: duas medições em cada ordem no run 50957098963, de 4,25 s a 5,25 s com o `app-role.sh` primeiro e 4,25 s e 4,27 s com o restart primeiro. Nenhuma ordem zera a janela, porque o pod novo só fica pronto depois do `ALTER ROLE`, e o Postgres guarda uma senha por papel. Zerar exige dois papéis com os mesmos privilégios, `tasks_app` e um segundo, alternando a cada rotação: o Deployment passa a usar o papel livre com a senha nova enquanto os pods antigos seguem no outro. É uma mudança em Terraform, `app-role.sh`, Deployment e `restore.sh`, e não foi feita.

O ensaio muda a revisão de `tasks-dev` no state do runner (de 1 para 2 e depois para 3), então um `terraform plan` depois dele no mesmo job proporia voltar o Secret à revisão 1 e gerar outra senha. Por isso nenhum passo depois dele no job `from-scratch` roda o Terraform.
