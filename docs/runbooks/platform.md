# Runbook: plataforma

Alertas dos grupos `pods`, `logging`, `kube-state-metrics`, `admission`, `certificates` e `argocd` em `infra/terraform/values/kube-prometheus-stack.yaml`. Os alertas deste runbook chegam ao receiver `sink`, que grava cada um como uma linha JSON no próprio log, com o link da seção certa em `runbook_url` ([Roteamento de alertas](../observabilidade.md#roteamento-de-alertas)):

```bash
kubectl logs deploy/alert-sink -n monitoring --context k3d-homelab --tail=20
```

## PodStuckCreateContainerError

Um container, comum ou init, está em `CreateContainerError` há 10 min. O caso visto neste cluster é o reinício do host ou do k3d: o containerd guarda o nome do container antigo e o novo falha com "failed to reserve container name".

Num cluster sem IP fixo, cada container recebe o IP pela ordem em que sobe. O agent que volta com outro IP reinicia o k3s até o nó ser atualizado (`failed to find interface with specified node ip`), e é nesses reinícios que o nome fica preso. No boot de 24/12/2026, o k3s do `k3d-homelab-agent-1` subiu 5 vezes. O `bootstrap.sh` fixa os IPs na criação do cluster ([IP fixo dos nós](../bootstrap.md#ip-fixo-dos-nós)); o cluster `homelab` do host é de 07/12/2026, anterior a isso, e segue com IP dinâmico até ser recriado. O `k3d node edit` recria o container do load balancer e perde o IP fixo dele. Se numa subida ele pegar antes o IP de um nó parado, esse nó não sobe (`Address already in use`). Para fixar de novo, anote o IP antes do `edit` e depois rode `docker stop`, `docker network disconnect k3d-homelab`, `docker network connect --ip <IP> k3d-homelab` e `docker start` no `k3d-homelab-serverlb`.

```bash
bash scripts/post-reboot.sh
```

O script lista os pods nesse estado, inclusive por init container, mostra o evento e imprime o `kubectl delete pod` de cada um. Depois de apagar o pod, o controlador dono cria outro com nome novo.

Ele sai com 1 se há pod preso, com 2 e a lista do que falta se algo ainda está subindo ou se a `tasks-api` está com zero réplicas pedidas (esperar não resolve: veja o Deployment a zero em [TasksApiAvailabilityBudgetBurnFast](tasks-api.md#tasksapiavailabilitybudgetburnfast)), e com 0 quando tudo está pronto: os nós respondem, os pods estão `Ready` e nenhum Deployment, StatefulSet ou DaemonSet tem pod a menos ou, no caso do Deployment, pod da versão anterior. O `Ready` da API só conta se o container que ela mostra é o que o kubelet está rodando. Logo depois do boot a API ainda guarda o status de antes do desligamento, e no `tasks-prod` ele só é atualizado depois que o `policy-controller-webhook` tem réplica disponível.

Sem internet, o webhook do policy-controller nega até a imagem que já roda ([ADR 0010](../adr/0010-verificacao-de-imagem-no-prod.md), Consequências). Apagar um pod preso do `tasks-prod` sem rede deixa o pod novo negado. A quebra de vidro é tirar o label antes de recriar, e devolvê-lo depois ([Quebra de vidro](../entrega.md#quebra-de-vidro)):

```bash
kubectl label namespace tasks-prod policy.sigstore.dev/include- --context k3d-homelab
```

### Reinício sem internet

O jeito de parar decide se o prod volta. Com `docker stop` ou `k3d cluster stop`, os pods do `k3d-homelab-server-0` que não são de DaemonSet são recriados na subida; com `docker kill`, os mesmos pods voltam. Foi assim no K3s 1.35.5 e no 1.35.12 ([run 51659359877](https://github.com/theunrealryan/homelab-k8s/actions/runs/51659359877)). Sem internet, o webhook nega o pod recriado: no [run 51656832277](https://github.com/theunrealryan/homelab-k8s/actions/runs/51656832277), depois de uma parada ordenada, o `postgres-0` do `tasks-prod` não foi criado e o `/ready` do prod seguia em 503 aos 243 s, com o dev em 200.

Antes de parar o cluster de propósito, confira se haverá internet na volta. Se o prod já está assim, religue a rede, e o StatefulSet cria o pod na próxima tentativa, ou use a quebra de vidro acima.

Sem internet o prod também não escala. O webhook cobre a atualização do ReplicaSet, então, se o pico de CPU da subida leva o HPA a pedir a terceira réplica, o Deployment fica com 2 pods e o `post-reboot.sh` sai com 2, dizendo que a última mudança ainda não foi processada ([run 51795960645](https://github.com/theunrealryan/homelab-k8s/actions/runs/51795960645)). As 2 réplicas continuam atendendo, e o HPA desiste sozinho uns 5 min depois do pico: com a escala forçada logo após a subida, tudo ficou pronto em 324 s ([run 51798691101](https://github.com/theunrealryan/homelab-k8s/actions/runs/51798691101)).

## KubeStateMetricsDown

O Prometheus não coleta o kube-state-metrics há 5 min. É dele que vem o estado dos objetos do Kubernetes, e sem ele ficam mudos o `TasksApiNoReplicasAvailable`, o `PolicyControllerWebhookDown`, o `PolicyControllerWebhookMissing`, o `PodStuckCreateContainerError` e os três do backup no cluster, além das regras `Kube*` do chart que leem as mesmas métricas. Já o `NamespaceAdmissionLabelMissing` dispara para os dois namespaces sem que falte label, porque não acha a série deles. Até ele voltar, olhe o prod e o último backup direto na API do Kubernetes:

```bash
kubectl get deploy,statefulset,cronjob -n tasks-prod --context k3d-homelab
kubectl get jobs -n tasks-prod --context k3d-homelab
```

Depois, a causa. Se o pod está `Ready`, o problema é a coleta: o ServiceMonitor ou a rede dentro do `monitoring`.

```bash
kubectl get pods -n monitoring --context k3d-homelab -l app.kubernetes.io/name=kube-state-metrics
kubectl describe deploy kube-prometheus-stack-kube-state-metrics -n monitoring --context k3d-homelab
kubectl logs deploy/kube-prometheus-stack-kube-state-metrics -n monitoring --context k3d-homelab --tail=50
kubectl get servicemonitor kube-prometheus-stack-kube-state-metrics -n monitoring --context k3d-homelab
```

## NamespaceAdmissionLabelMissing

Há 30 min o `tasks-prod` está sem `pod-security.kubernetes.io/enforce=restricted` ou `policy.sigstore.dev/include=true`, ou o `tasks-dev` está sem o primeiro. Pods que já rodam continuam, mas os novos entram sem o Pod Security ou sem a verificação de imagem. O caso esperado é o break-glass do policy-controller ([Verificação de imagem](../entrega.md#verificação-de-imagem)) sem a volta do label. Se não há incidente aberto, devolva os labels pelo manifesto:

```bash
kubectl get namespace tasks-prod tasks-dev --show-labels --context k3d-homelab
kubectl apply -f k8s/overlays/prod/namespace.yaml -f k8s/overlays/dev/namespace.yaml --context k3d-homelab
```

O alerta lê `kube_namespace_labels` do kube-state-metrics, que só exporta esses dois labels (`metricLabelsAllowlist`). Sem o kube-state-metrics, ele também dispara.

## PolicyControllerWebhookDown

O Deployment `policy-controller-webhook` está sem réplica disponível há 5 min, ou foi apagado com o webhook ainda registrado na API do Kubernetes. O webhook tem `failurePolicy: Fail`, então até ele voltar o `tasks-prod` não recebe pod novo, e a API do Kubernetes recusa atualizar o status dos pods, Jobs, Deployments e StatefulSets de lá ([Quebra de vidro](../entrega.md#quebra-de-vidro)). O que o `kubectl get` mostra do prod pode ser de antes da queda. O `TasksApiNoReplicasAvailable` lê esse mesmo status e não dispara nem com a API parada.

Veja primeiro se o prod responde. O `/ready` consulta o Postgres, e o `up` vem da coleta de cada pod da API:

```bash
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: tasks.localhost' https://127.0.0.1:8443/ready
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'up{job="tasks-api", namespace="tasks-prod"}'
```

Depois, a causa. O status dos pods do `cosign-system` continua valendo, porque o webhook não cobre esse namespace:

```bash
kubectl get pods -n cosign-system --context k3d-homelab -o wide
kubectl describe deploy policy-controller-webhook -n cosign-system --context k3d-homelab
kubectl logs deploy/policy-controller-webhook -n cosign-system --context k3d-homelab --tail=50
```

Se o prod está fora e o webhook não volta, a quebra de vidro tira o `tasks-prod` do webhook: pods novos sobem e o status volta a ser atualizado, sem a verificação de imagem:

```bash
kubectl label namespace tasks-prod policy.sigstore.dev/include- --context k3d-homelab
kubectl get pods -n tasks-prod --context k3d-homelab --watch
```

Espere o `postgres-0` e os pods da API ficarem prontos. Devolva o label só com o webhook de pé, senão o prod volta a recusar pod novo:

```bash
kubectl get deploy policy-controller-webhook -n cosign-system --context k3d-homelab
kubectl apply -f k8s/overlays/prod/namespace.yaml --context k3d-homelab
```

O alerta espera 5 min porque o webhook também fica sem réplica num boot. No de 24/12/2026, o Prometheus registrou 0 réplicas às 14:19:30 e às 14:20:00 UTC, e 2 às 14:20:30.

## PolicyControllerWebhookMissing

O `ValidatingWebhookConfiguration` `policy.sigstore.dev` não existe há 30 min. Sem ele a API do Kubernetes não consulta o policy-controller, e o `tasks-prod` aceita pod novo com qualquer imagem de container. O Pod Security continua valendo. É o contrário do [PolicyControllerWebhookDown](#policycontrollerwebhookdown), em que o webhook continua registrado e o prod recusa pod novo. A causa provável é o release do policy-controller destruído, ou o objeto apagado à mão:

```bash
kubectl get validatingwebhookconfiguration,mutatingwebhookconfiguration policy.sigstore.dev --context k3d-homelab
helm list -n cosign-system --kube-context k3d-homelab
kubectl get clusterimagepolicies --context k3d-homelab
```

Recrie pelo Terraform. Com o release destruído, as políticas sumiram junto, e entre os dois comandos o prod nega todo pod novo. Se só o objeto foi apagado, o `plan` não mostra diferença; troque o release com `-replace=helm_release.policy_controller` no primeiro comando:

```bash
terraform -chdir=infra/terraform apply
terraform -chdir=infra/terraform apply -replace=helm_release.image_policies
```

Depois, confira a proveniência das imagens que entraram na janela sem verificação, com cada `imageID` da lista:

```bash
kubectl get pods -n tasks-prod --context k3d-homelab \
  -o jsonpath='{range .items[*]}{.metadata.name}{range .status.initContainerStatuses[*]} {.imageID}{end}{range .status.containerStatuses[*]} {.imageID}{end}{"\n"}{end}'
gh attestation verify "oci://<imageID>" --repo theunrealryan/homelab-k8s \
  --signer-workflow theunrealryan/homelab-k8s/.github/workflows/ci.yml --source-ref refs/heads/main
```

## CertificateExpiringSoon

Um `Certificate` do cert-manager vence em menos de 20 dias. Os certificados da API e o `blackbox-exporter-ca`, da sonda do prod, valem 90 dias e o cert-manager os renova quando faltam 30, então esse alerta indica renovação travada.

```bash
kubectl get certificate,certificaterequest -A --context k3d-homelab
kubectl describe certificate <NOME> -n <NS> --context k3d-homelab
kubectl logs deploy/cert-manager -n cert-manager --context k3d-homelab --tail=100
```

Confira se o `ClusterIssuer` `homelab-ca` está `Ready` e se o webhook do cert-manager responde: a NetworkPolicy `cert-manager-webhook` precisa deixar a porta 10250 aberta para o kube-apiserver.

Corrigida a causa, o cert-manager só tenta de novo depois do intervalo da última falha: 1 h depois da primeira, 2 h depois da segunda, dobrando a cada falha seguida (descrição de `failedIssuanceAttempts` no CRD). Para reemitir na hora, a documentação do cert-manager indica o [`cmctl renew`](https://cert-manager.io/docs/reference/cmctl/#renew), uma ferramenta à parte que precisa ser [instalada](https://cert-manager.io/docs/reference/cmctl/#installation):

```bash
cmctl renew <NOME> -n <NS> --context k3d-homelab
```

## CertManagerMetricsAbsent

O Prometheus não tem `certmanager_certificate_expiration_timestamp_seconds` há 15 min, então o alerta acima não consegue disparar. A NetworkPolicy `metrics-from-prometheus` no `cert-manager` só libera a porta 9402 para o Prometheus; confira o ServiceMonitor `cert-manager` e o target no Prometheus:

```bash
kubectl get pods,servicemonitor -n cert-manager --context k3d-homelab
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'up{job="cert-manager"}'
```

## ArgoAppOutOfSync

O Application `tasks-prod` está há mais de 1 h fora de `Synced`. O primeiro comando mostra em qual dos dois estados:

- `OutOfSync`: o cluster está diferente da `main`. O sync é manual, então isso aparece toda vez que um PR muda `k8s/overlays/prod` ou `k8s/base` e o sync não foi feito.
- `Unknown`: o Argo CD não conseguiu comparar, e não dá para saber se há diferença. O motivo está em `.status.conditions`, no terceiro comando. Os casos comuns são o `argocd-repo-server` fora, o GitHub inacessível ou um manifesto que não renderiza.

```bash
kubectl get application tasks-prod -n argocd --context k3d-homelab \
  -o jsonpath='{.status.sync.status} {.status.sync.revision}{"\n"}'
kubectl get application tasks-prod -n argocd --context k3d-homelab \
  -o jsonpath='{range .status.resources[?(@.status!="Synced")]}{.kind}/{.name}{"\n"}{end}'
kubectl get application tasks-prod -n argocd --context k3d-homelab \
  -o jsonpath='{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}'
```

Em `OutOfSync`, se a lista traz um recurso que não existe mais no Git (um ConfigMap gerado com hash antigo, por exemplo), ele sobrou de um sync feito sem prune. Rode `bash scripts/prod-sync.sh <SHA> --dry-run` e confira que só esse recurso aparece em `o prune remove` antes do sync real, com `--prune` no lugar de `--dry-run`. Se a lista traz recursos do Git, faça o sync pela seção [Promover de dev para prod](../entrega.md#promover-de-dev-para-prod) de Entrega.

## ArgoAppUnhealthy

O `tasks-prod` está com saúde diferente de `Healthy` e `Progressing` há 10 min. A saúde agrega a dos recursos, mas o Argo CD não grava a de cada um no Application. Procure o doente direto no namespace:

```bash
kubectl get deploy,statefulset,hpa,pvc,certificate,ingress,cronjob -n tasks-prod --context k3d-homelab
```

Se for o Deployment, siga o runbook da API (`tasks-api.md`). Nos outros, o motivo está no `kubectl describe`.

## ArgoMetricsAbsent

O Prometheus não tem `argocd_app_info` há 15 min, então os dois alertas acima não disparam. Confira o pod `argocd-application-controller-0` e o ServiceMonitor `argocd-application-controller` no `argocd`. As métricas do Argo CD só aceitam conexões vindas do namespace `monitoring`.

```bash
kubectl get pod argocd-application-controller-0 -n argocd --context k3d-homelab
kubectl get servicemonitor argocd-application-controller -n argocd --context k3d-homelab
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'up{job="argocd-application-controller-metrics"}'
```

## AlloyNotDeliveringLogs

O Alloy não enviou nenhuma linha de log ao Loki nos últimos 10 min, por 10 min seguidos, ou o Prometheus não tem `loki_write_sent_entries_total` do `job="alloy"`. O cluster loga o tempo todo, então uma taxa zero significa que os logs dos pods não estão sendo guardados. Um Alloy fora do ar também dispara `TargetDown` e `KubePodNotReady`; este alerta cobre o Alloy de pé que não entrega, por exemplo com o Loki fora do ar ou sem alcançar a API do Kubernetes.

```bash
kubectl get pods -n monitoring --context k3d-homelab -l app.kubernetes.io/name=alloy
kubectl logs deploy/alloy -n monitoring -c alloy --context k3d-homelab --tail=50
kubectl get pod loki-0 -n monitoring --context k3d-homelab
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'up{job=~"alloy|monitoring/loki"}'
```

Se o `up` do `alloy` não aparece, confira o ServiceMonitor `alloy` e a NetworkPolicy `alloy`, que só libera o Prometheus. Se o `loki-0` não está pronto, siga o pod até voltar: o Alloy reenvia os lotes até 10 vezes. Ele descarta quando esgota as tentativas e, sem reenviar, quando o Loki responde 4xx diferente de 429 ([documentação do componente](https://grafana.com/docs/alloy/v1.22/reference/components/loki/loki.write/)). O `loki_write_dropped_entries_total` conta os dois casos desde que o pod do Alloy nasceu:

```bash
kubectl exec -n monitoring prometheus-kube-prometheus-stack-prometheus-0 -c prometheus --context k3d-homelab -- promtool query instant http://localhost:9090 'loki_write_dropped_entries_total{job="alloy"}'
kubectl logs deploy/alloy -n monitoring -c alloy --context k3d-homelab | grep 'final error sending batch'
```

Um valor que apareceu na troca do pod do Alloy não indica perda por si só. As posições de leitura ficam num `emptyDir`: o pod novo relê os logs desde o começo, e o Loki recusa com 400 as linhas antigas demais, que o pod anterior já tinha entregado. Em 25/12/2026, 00:48 UTC, foram 25.428 entradas, e a comparação com o que o Loki guarda não achou perda. O `increase()` não mostra esse salto, porque a série já nasce com ele.

## NodeClockNotSynchronising

O kernel informa, há 1 h sem interrupção, que o relógio de um nó não está sincronizado. A regra é do kube-prometheus-stack, que espera 10 min. Em 25 e 26/12/2026 ela disparou em três episódios de 26 a 36 min que passaram sozinhos, sem nenhuma amostra fora de ordem no Prometheus, e por isso o `for` subiu para 1 h. Os nós são containers na VM do Docker Desktop e usam o relógio dela.

O `node_timex_offset_seconds` fica em 0 enquanto o kernel está sem sincronia, então compare as horas:

```bash
docker exec k3d-homelab-server-0 date -u; date -u
curl -sI https://www.cloudflare.com | grep -i '^date'
```

Com um desvio de minutos, os painéis ficam vazios, e sincronizar o relógio do Windows resolveu ([Problemas encontrados](../medicoes.md#problemas-encontrados)). No dev, o PITR pode ver uma base no futuro ([ADR 0020](../adr/0020-arquivamento-de-wal-e-pitr-no-dev.md)). Se as três horas batem, não há o que corrigir no cluster.

## Terraform apply que falhou no meio

Sem alerta. Dois casos em que repetir o `apply` não basta.

### Troca de senha

Se a API do cluster cai enquanto o Terraform grava um Secret, o provider registra a revisão nova no state mesmo com o erro. O valor é *write-only*, então o Terraform não vê que o Secret ficou com a senha antiga: o `apply` seguinte diz `No changes`. Os scripts que levam a senha ao banco e as conferências também passam, porque Secret e banco têm a mesma senha antiga. Se ela vazou, continua valendo.

Antes do `apply`, anote a versão do Secret que vai mudar. Depois, ela tem de ser outra:

```bash
kubectl get secret <SECRET> -n <NS> --context k3d-homelab -o jsonpath='{.metadata.resourceVersion}{"\n"}'
```

Se o `apply` deu erro ou a versão é a mesma, suba o default da revisão em `infra/terraform/variables.tf` mais uma vez (de 2 para 3), em outro PR, e aplique. Repetir com a mesma revisão não troca nada. Não use `-var`: o `apply` seguinte volta ao default e troca a senha de novo.

A senha do Argo CD está em dois Secrets do namespace `argocd`: o texto em `argocd-admin` e o hash em `argocd-secret`. Confira os dois. Se só o primeiro mudou, a senha que o Terraform mostra não entra na UI, e a saída é a mesma. Depois da troca, reinicie o servidor, porque o provider regrava o `argocd-secret` inteiro, sem o certificado que o servidor guardava nele, e refaça o port-forward:

```bash
kubectl rollout restart deploy/argocd-server -n argocd --context k3d-homelab
kubectl rollout status deploy/argocd-server -n argocd --context k3d-homelab --timeout=180s
```

Reproduzido em 26/12/2026 contra uma API simulada, com o provider kubernetes 3.6.0: erro 500 nos três Secrets do Postgres e no `argocd-secret`, e conexão derrubada no `postgres-api`. A revisão seguinte gravou a senha no `postgres-api`, o Secret em que esse passo foi testado.

### Upgrade de chart

Se o Terraform morre no meio de um upgrade (terminal fechado, reinício do Windows), o release fica em `pending-upgrade`, e todo `apply` falha com `another operation (install/upgrade/rollback) is in progress`. Volte para a última revisão `deployed` e aplique de novo:

```bash
helm history <RELEASE> -n <NS> --kube-context k3d-homelab
helm rollback <RELEASE> <REVISÃO> -n <NS> --kube-context k3d-homelab
```

Reproduzido em 26/12/2026 com um chart mínimo e o provider helm 3.3.0.
