# Runbook: plataforma

Alertas dos grupos `pods`, `certificates` e `argocd` em `infra/terraform/values/kube-prometheus-stack.yaml`.

## PodStuckCreateContainerError

Um container está em `CreateContainerError` há 10 min. O caso visto neste cluster é o reinício do host ou do k3d: o containerd guarda o nome do container antigo e o novo falha com "failed to reserve container name".

```bash
bash scripts/post-reboot.sh
```

O script lista os pods nesse estado, inclusive por init container, mostra o evento e imprime o `kubectl delete pod` de cada um. Depois de apagar o pod, o controlador dono cria outro com nome novo.

## CertificateExpiringSoon

Um `Certificate` do cert-manager vence em menos de 20 dias. Os certificados da API valem 90 dias e o cert-manager os renova quando faltam 30, então esse alerta indica renovação travada.

```bash
kubectl get certificate,certificaterequest -A --context k3d-homelab
kubectl describe certificate <NOME> -n <NS> --context k3d-homelab
kubectl logs deploy/cert-manager -n cert-manager --context k3d-homelab --tail=100
```

Confira se o `ClusterIssuer` `homelab-ca` está `Ready` e se o webhook do cert-manager responde: a NetworkPolicy `cert-manager-webhook` precisa deixar a porta 10250 aberta para o kube-apiserver.

## CertManagerMetricsAbsent

O Prometheus não tem `certmanager_certificate_expiration_timestamp_seconds` há 15 min, então o alerta acima não consegue disparar. A NetworkPolicy `metrics-from-prometheus` no `cert-manager` só libera a porta 9402 para o Prometheus; confira o ServiceMonitor `cert-manager` e o target no Prometheus.

## ArgoAppOutOfSync

O Application `tasks-prod` está diferente da `main` há mais de 1 h. O sync é manual, então isso aparece toda vez que um PR muda `k8s/overlays/prod` ou `k8s/base` e o sync não foi feito.

```bash
kubectl get application tasks-prod -n argocd --context k3d-homelab \
  -o jsonpath='{.status.sync.status} {.status.sync.revision}{"\n"}'
kubectl get application tasks-prod -n argocd --context k3d-homelab \
  -o jsonpath='{range .status.resources[?(@.status!="Synced")]}{.kind}/{.name}{"\n"}{end}'
```

Se a lista traz um recurso que não existe mais no Git (um ConfigMap gerado com hash antigo, por exemplo), ele sobrou de um sync feito sem prune. O sync documentado no README passa `"prune":true`: rode o dry-run e confira em `.status.operationState.syncResult.resources` que só esse recurso aparece como `pruned (dry run)` antes do sync real. Se a lista traz recursos do Git, faça o sync pela seção "Promover de dev para prod" do README.

## ArgoAppUnhealthy

O `tasks-prod` está com saúde diferente de `Healthy` e `Progressing` há 10 min. A saúde agrega a dos recursos: siga o runbook da API (`tasks-api.md`) se for o Deployment, ou `kubectl describe` no recurso apontado em `.status.resources`.

## ArgoMetricsAbsent

O Prometheus não tem `argocd_app_info` há 15 min, então os dois alertas acima não disparam. Confira o pod `argocd-application-controller-0` e o ServiceMonitor `argocd-application-controller` no `argocd`. As métricas do Argo CD só aceitam conexões vindas do namespace `monitoring`.
