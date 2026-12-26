# Entrega: promoção, Argo CD, TLS e verificação de imagem

[Voltar ao README](../README.md)

## Promover de dev para prod

Os dois ambientes vivem no mesmo cluster, em namespaces separados ([ADR 0003](adr/0003-dev-e-prod-no-mesmo-cluster.md)). O `tasks-dev` tem `LimitRange` e `ResourceQuota` (4 CPUs e 3 GiB de limites somados), para um teste de carga no dev não passar de 4 dos 8 vCPUs do notebook. O `LimitRange` põe limite de 1 CPU em todo container do dev que não declara o seu, e o prod não tem limite de CPU ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)): um teste de carga no dev não reproduz o comportamento de CPU do prod. A mudança passa pelo `dev` primeiro, e a `main` só aceita PR com os checks `app`, `manifests`, `terraform` e `e2e` passando:

1. Testar a mudança no `tasks-dev` com um build local, antes do PR. O `homelab-ca.crt` dos comandos vem do cluster: extraia-o com o `kubectl get secret homelab-ca` de [TLS](#tls) se ainda não existir. O `kubectl set image` troca a imagem só até o próximo `kubectl apply -k`, que volta o dev ao que está no Git:

   ```bash
   docker build -t tasks-api:dev app && k3d image import tasks-api:dev -c homelab
   kubectl -n tasks-dev set image deployment/tasks-api migrate=tasks-api:dev api=tasks-api:dev --context k3d-homelab
   bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost homelab-ca.crt
   kubectl apply -k k8s/overlays/dev --context k3d-homelab
   ```

2. Abrir PR. O CI roda testes com Postgres real, valida os manifests, sobe um K3s descartável com o build do commit, faz o smoke test e um teste de carga curto.
3. Depois do merge, o CI publica a imagem `ghcr.io/<OWNER>/homelab-k8s/tasks-api:sha-<SHA>` e escaneia o digest publicado. Com achado HIGH ou CRITICAL com correção, o job falha e a imagem fica sem atestado. Esse build é outro, e o digest publicado ainda não rodou em lugar nenhum.
4. Conferir a origem da imagem com o `gh attestation verify` de [Verificação de imagem](#verificação-de-imagem) (repositório, workflow `ci.yml` e `refs/heads/main`, os mesmos que a política de admissão exige) e, em outro PR, atualizar `newTag` e `digest` nos overlays `dev` e `prod`. O digest vem de `docker buildx imagetools inspect <imagem>:sha-<SHA>`, com o SHA do commit de código que o CI publicou. O Kustomize gera `tag@digest`, e o kubelet usa o digest, então um novo push na mesma tag não muda o que roda. O check `manifests` falha se os dois overlays fixarem imagens diferentes, e o workflow `bootstrap` sobe o cluster do zero com os overlays do PR. Antes do merge, aplicar o overlay dev da branch e rodar o smoke do dev: é ali que o digest publicado roda pela primeira vez.
5. Os dois scripts de conferência deste passo dependem de quem promove: o `prod-sync.sh` não os chama. Depois do merge, rodar `bash scripts/slo-gate.sh`, que confere os alertas de SLO disparados no prod pela [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md). Com queima rápida de orçamento (`critical`) ou com o `TasksApiProbeFailing` da [sonda](observabilidade.md#sonda-do-prod) disparado, o script lista o alerta e sai com 1. A exceção da ADR é a própria correção: com `SLO_GATE_REASON="<motivo>"`, o script lista o alerta e sai com 0, e o motivo vai no PR. Também sai com 1, com ou sem `SLO_GATE_REASON`, se a consulta ao Prometheus falhar, se o Traefik não estiver sendo coletado ou se não houver requisição do prod medida desde que o Traefik subiu: sem esse dado nenhum alerta de SLO dispara, e a promoção espera. Com menos de 50 requisições sem erro na última hora e nas últimas 6 h, o alerta de queima rápida pode não disparar: o script avisa e sai com 0. Queima lenta (`warning`) aparece na saída sem erro: a promoção segue se a causa for conhecida, estiver registrada no PR e não estiver no que vai ser promovido.

   Em seguida, rodar `git fetch origin` e `bash scripts/prod-preflight.sh <SHA do merge da promoção> k3d-homelab data-postgres-0,postgres-backups`: o script lê os manifestos com `git show` no repositório local, e a revisão é o commit do merge do PR de promoção (o mesmo que vai no `prod-sync.sh`), não o SHA da imagem do passo 3. Ele sai com 1 se o StatefulSet e o CronJob de backup dessa revisão não têm exatamente uma referência de imagem do Postgres, se ela não é a do GHCR deste repositório, fixada por digest (a oficial é recusada), se a política de admissão do cluster não cobre o repositório dela, se a `postgres-provenance` não está com `mode: enforce`, se o namespace `tasks-prod` está sem o label `policy.sigstore.dev/include=true` ou tem o `webhooks.knative.dev/exclude`, que desliga a verificação mesmo com o primeiro, se o `gh attestation verify` não acha o atestado de proveniência do digest (repositório, workflow `ci.yml` e `refs/heads/main`), se algum PVC do `tasks-prod` está marcado para remoção, ou se os PVs dele não são exatamente os dois do comando, `Bound` e com `reclaimPolicy: Retain`. Apagar o PVC de um PV com `Delete` apaga os dados, e o `bootstrap.sh` deixa os dois PVs do prod com `Retain`. Para religar um PV `Released`, veja o [runbook de backup](runbooks/backup.md#pvc-do-prod-apagado).

   Depois, sincronizar o Application `tasks-prod` com o `scripts/prod-sync.sh` no SHA do merge da promoção ([Argo CD](#argo-cd)) e rodar o smoke:

```bash
kubectl -n tasks-prod rollout status deployment/tasks-api --context k3d-homelab
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.localhost homelab-ca.crt
```

O prod tem HPA de 2 a 4 réplicas por CPU ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)), `PodDisruptionBudget` e mais memória.

### Voltar uma versão

Escolher a revisão pelo histórico do Application e rodar o `prod-sync.sh` com ela ([runbook](runbooks/tasks-api.md#volta-para-a-revisão-anterior); com um sync em curso, [Voltar com um sync preso](#voltar-com-um-sync-preso)) e, em seguida, abrir o PR que reverte a promoção. Até o merge desse PR, o Application aparece `OutOfSync`, o `ArgoAppOutOfSync` dispara depois de 1 h, e um sync da `main` traria a versão com defeito de volta. No ensaio de 15/12/2026 (UTC), a volta de `sha-ac762aa` para `sha-e150d38` levou 88 s até o rollout terminar, e o avanço de novo, 70 s; uma sonda em `GET /tasks`, com 0,2 s de pausa entre as requisições, teve 466 respostas 200 e nenhuma falha nas duas trocas. Um `kubectl rollout undo` seria desfeito no próximo sync.

## Argo CD

O Argo CD gerencia só o `tasks-prod` ([ADR 0008](adr/0008-argo-cd-so-no-prod-com-sync-manual.md)). O Application lê `k8s/overlays/prod` da `main` e nunca sincroniza sozinho: sem `automated` e sem finalizer de cascata. O prune não fica na política do Application: o dry-run do `prod-sync.sh` lista o que sairia, e o sync só remove com `--prune`. O StatefulSet e o PVC dos backups levam `Prune=false,Delete=false`. O Argo roda sem ClusterRole: enxerga só o `tasks-prod`, e só os tipos listados em `argocd_managed_resources` no `argocd.tf` (sem Secrets, ServiceAccounts nem RBAC), sem recursos de cluster, por isso o Namespace fica fora do app e é criado com `kubectl apply -f`. O controller escreve só nos tipos que o overlay aplica; nos filhos que ele só observa (pods, ReplicaSets, ControllerRevisions, Endpoints, EndpointSlices, Jobs e CertificateRequests, em `argocd_observed_resources`), tem só `get`, `list` e `watch`. O `argocd-server`, que atende a interface e a API, tem `get` e `patch` nos tipos que o app usa e `delete` em todos eles menos PVC. O controller também não apaga PVC (`argocd_undeletable_resources`), e um Delete num PVC pela interface passa pela conta do `argocd-server`, que não tem o verbo: `kubectl auth can-i delete persistentvolumeclaims -n tasks-prod --as=system:serviceaccount:argocd:argocd-application-controller --context k3d-homelab` responde `no`, e com `--as=system:serviceaccount:argocd:argocd-server` também; `patch` responde `yes` nas duas (conferido em 20/12/2026). Sem `--as`, o comando usa a identidade do kubeconfig, que é admin, e responde `yes`. Isso segura o clique errado, não alguém decidido: com `patch` e `delete` no StatefulSet, ou com `patch` nos `ownerReferences` de um PVC, ainda dá para levar o Kubernetes a apagar o volume. Todo PVC do overlay precisa de `Prune=false`; sem a anotação, o prune de um PVC tirado do Git tentaria um delete que o RBAC nega, e o sync falharia. O PVC de dados do Postgres vem do `volumeClaimTemplates` do StatefulSet e o Argo não o rastreia. As opções de sync `Replace=true` e `Force=true` apagam antes de recriar e falhariam em PVC; nenhuma está em uso. Depois da mudança, o sync com prune que promoveu a imagem `sha-ac762aa` terminou `Succeeded`. `kubectl auth can-i get secrets --as=system:serviceaccount:argocd:argocd-server -n tasks-prod` responde `no`, e manifesto, logs e árvore do app continuam respondendo 200 pela API. O AppProject `tasks-prod` aceita só este repositório e só esse namespace, e bloqueia `Role` e `RoleBinding`; o projeto `default` não permite nada.

A UI não tem Ingress. Para abrir, faça um port-forward e entre como `admin` em https://localhost:8081 (certificado autoassinado):

```bash
kubectl port-forward svc/argocd-server -n argocd 8081:443 --context k3d-homelab
terraform -chdir=infra/terraform output -raw argocd_admin_password_command
```

Para trocar a senha, suba o default de `argocd_admin_password_revision` em `infra/terraform/variables.tf` num PR e, depois do merge, siga [Troca de senha](runbooks/platform.md#troca-de-senha): a senha está em dois Secrets, e o servidor precisa reiniciar.

O sync manual também sai pelo `scripts/prod-sync.sh`, sem a CLI do Argo. Primeiro só o dry-run, depois de verdade:

```bash
git fetch origin && sha=$(git rev-parse origin/main)
bash scripts/prod-sync.sh "$sha" --dry-run
bash scripts/prod-sync.sh "$sha"
```

O script exige o SHA completo de um merge na `main`, e recusa o de um commit do PR, que pode mudar NetworkPolicies e comandos sem ter passado pelos checks do merge. A volta para uma revisão antiga da `main` continua valendo. `--unmerged` pula essa conferência e serve aos testes do CI, que sincronizam a ponta do PR. O script mostra o que o prune removeria e, sem `--dry-run`, repete o dry-run e segue para o sync. Se o dry-run lista alguma remoção, ele para antes do sync: confira a lista e rode de novo com `--prune`. Cada pedido leva um identificador em `operation.info`, e o script só aceita o resultado da operação com esse identificador, em `Succeeded` e no SHA pedido: o `operationState` guarda a última operação, mesmo de outro dia. Sem resultado em 180 s no dry-run ou 900 s no sync (`DRY_RUN_LIMIT_S` e `SYNC_LIMIT_S`), ele sai com 1, avisa que a operação continua no Argo CD e mostra o comando para olhar. Uma leitura que falha no meio não encerra a espera. Se a operação de outra pessoa começa antes, ele sai na hora e diz de quem é.

Antes do sync, `kubectl diff -k k8s/overlays/prod --context k3d-homelab` mostra o que vai mudar. Se o prod passar a usar um tipo de CRD instalado depois que o controller subiu, reinicie o `argocd-application-controller` antes: o *server-side diff* não conhece o schema e a sync falha com `unable to resolve parseableType`. O sync vai pelo SHA do merge, não por `main`, para que o dry-run, o sync real e o registro em `status.operationState.syncResult.revision` apontem para o mesmo commit mesmo que outro PR entre no meio.

O Prometheus coleta as métricas do controller do Argo. `ArgoAppOutOfSync` avisa quando o Application fica fora de `Synced` por mais de 1 h: falta o sync manual depois de um merge, alguém mudou o cluster à mão ou o Argo não conseguiu comparar com a `main` (`Unknown`); `ArgoAppUnhealthy` avisa saúde fora de `Healthy` e `Progressing` por 10 min; `ArgoMetricsAbsent` avisa quando as métricas somem. O AppProject tem `orphanedResources.warn`: um recurso criado à mão no `tasks-prod`, sem a marca de rastreio do Argo, aparece como condição no Application. Só entram os tipos que o controller enxerga, então Secrets e ServiceAccounts ficam de fora. Um recurso que o Argo criou e que saiu do Git é outro caso: continua rastreado e deixa o Application `OutOfSync` por precisar de prune. Foi o que aconteceu depois da promoção de 14/12/2026: o ConfigMap gerado `postgres-backup-299k7k6mcc`, da versão anterior do script de backup, ficou no cluster, e o `argocd_app_info` passou a mostrar `sync_status="OutOfSync"` com saúde `Healthy`, o caso que o `ArgoAppOutOfSync` cobre. Desde então, o dry-run do `prod-sync.sh` roda com prune e, se lista alguma remoção, o script para e pede `--prune`. Em 14/12/2026, o dry-run com prune listou como `pruned (dry run)` exatamente os três ConfigMaps gerados que tinham sobrado (`postgres-backup-299k7k6mcc`, `postgres-backup-5cdd8t9f2g` e `postgres-initdb-c5tkff45m9`), entre 24 recursos; o sync real apagou os três, o Application voltou a `Synced`, e o StatefulSet, o CronJob e os dois PVCs continuaram no lugar. O prod não recebe mais `kubectl apply`: o Argo aplica com *server-side apply* e a anotação `last-applied-configuration` do `kubectl` fica desatualizada. A senha do `admin` segue o padrão do Grafana: gerada no apply, fora do state, trocada subindo o default de `argocd_admin_password_revision` em `variables.tf`. Com `-var`, o `plan` seguinte sem o `-var` volta à revisão anterior e troca a senha de novo.

### Voltar com um sync preso

Com uma operação em `Running`, o Argo CD v3.6.7 continua a que está em curso, ignora um pedido novo e o apaga quando ela termina, sem erro. Se o sync quebrou o Postgres do prod, a operação espera o StatefulSet ficar saudável e não deixa a volta começar. Por isso o `prod-sync.sh` recusa o pedido nesse caso e mostra a revisão em curso, há quanto tempo ela roda e o recurso que a segura. Com `--terminate=<início>`, o valor que a recusa mostra, ele confere que a operação ainda é a mesma, encerra do mesmo jeito que o botão *Terminate* da UI (`status.operationState.phase` em `Terminating`), espera até 120 s pelo fim e só então faz o dry-run e o sync:

```bash
bash scripts/prod-sync.sh <SHA da volta> --terminate=<início>
```

Se o `postgres-0` está quebrado, voltar o template não basta: o StatefulSet espera o pod quebrado ficar pronto antes de trocá-lo ([Forced rollback](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/#forced-rollback)). O script avisa e continua esperando enquanto você apaga o pod em outro terminal. O volume de dados é do PVC e fica. Se o PVC `data-postgres-0` está marcado para remoção, o script avisa para não apagar o pod, porque só ele mantém o PVC:

```bash
kubectl delete pod postgres-0 -n tasks-prod --context k3d-homelab
```

O `tests/rollback/run.sh` ensaia isso no job `from-scratch`, com um sync que põe um parâmetro inválido no Postgres do prod. Medido no [run 51733976481](https://github.com/theunrealryan/homelab-k8s/actions/runs/51733976481), num runner do GitHub:

| Etapa | Resultado |
| --- | --- |
| Sync com o parâmetro inválido | `postgres-0` em `CrashLoopBackOff` e `/ready` em 503 em cerca de 20 s, operação em `Running` |
| Só o `kubectl patch` de `.operation` com o SHA bom | 45 s depois, a mesma operação em curso e o StatefulSet com o parâmetro inválido. Na primeira versão do ensaio, 120 s sem mudança ([run 51702192362](https://github.com/theunrealryan/homelab-k8s/actions/runs/51702192362)) |
| `prod-sync.sh` sem `--terminate` | Recusa, com `waiting for healthy state of apps/StatefulSet/postgres` e o início da operação |
| `prod-sync.sh --terminate=<início>` | Operação encerrada em 3 s e dry-run em 3 s; o template voltou e o `postgres-0` continuou o quebrado |
| `kubectl delete pod postgres-0` | Sync em `Succeeded`, `/ready` em 200 e as mesmas 3 tarefas, 47 s depois do `--terminate` |

O ensaio inteiro levou 114 s.

## TLS

O cert-manager (v1.21.4, instalado pelo Terraform em `tls.tf`) emite os certificados do Ingress a partir de uma CA local ([ADR 0009](adr/0009-tls-com-ca-local-na-porta-8443.md)). A CA raiz é autoassinada, vale 10 anos e mantém a mesma chave na renovação (`rotationPolicy: Never`). Ela tem *name constraints* críticas: só vale para `localhost` e seus subdomínios, `127.0.0.0/8` e `::1`. Cada ambiente tem um Certificate de 90 dias para o próprio host, renovado 30 dias antes do fim.

A API responde em HTTPS em `127.0.0.1:8443`. Em HTTP, na `8080`, um `IngressRoute` com o Middleware `redirectScheme` devolve 302 para `https://<host>:8443`, com o mesmo caminho e a mesma query, sem HSTS. O Grafana continua em HTTP. O TLS mora no component `k8s/components/tls`; no dev, o component `k8s/overlays/dev/tls` troca o host, e o e2e do CI tira essa linha do overlay para continuar em HTTP sem cert-manager.

Do cluster sai só o certificado da CA, nunca a chave. Para o curl, passe o arquivo ao `smoke.sh`:

```bash
kubectl get secret homelab-ca -n cert-manager --context k3d-homelab -o jsonpath='{.data.ca\.crt}' | base64 -d > homelab-ca.crt
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost homelab-ca.crt
```

Para o navegador, instale a CA no repositório do sistema; o nome do certificado é `homelab local CA`.

| Sistema | Instalar | Remover |
| --- | --- | --- |
| Windows (Edge e Chrome, repositório do usuário) | `certutil -user -addstore Root homelab-ca.crt` | `certutil -user -delstore Root "homelab local CA"` |
| Linux, Debian e Ubuntu (curl e clientes que leem o repositório do sistema) | `sudo cp homelab-ca.crt /usr/local/share/ca-certificates/homelab-ca.crt && sudo update-ca-certificates` | `sudo rm /usr/local/share/ca-certificates/homelab-ca.crt && sudo update-ca-certificates --fresh` |
| Linux, Chrome (banco NSS do usuário, pacote `libnss3-tools`) | `certutil -d sql:$HOME/.pki/nssdb -A -t "C,," -n "homelab local CA" -i homelab-ca.crt` | `certutil -d sql:$HOME/.pki/nssdb -D -n "homelab local CA"` |
| macOS (Keychain do sistema) | `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain homelab-ca.crt` | `sudo security remove-trusted-cert -d homelab-ca.crt && sudo security delete-certificate -c "homelab local CA" -t /Library/Keychains/System.keychain` |

No Linux, se o banco NSS não existir, `certutil -d sql:$HOME/.pki/nssdb -N --empty-password` o cria. Nas versões novas do Chromium o banco padrão é `$HOME/.local/share/pki/nssdb`, mas ele só o usa se `$HOME/.pki/nssdb` não existir ([documentação do Chromium](https://chromium.googlesource.com/chromium/src/+/main/docs/linux/cert_management.md)). Os comandos do macOS seguem a página do manual do `security`.

Os comandos do Linux foram rodados num container Ubuntu 24.04 descartável, com uma CA de teste de mesmo nome e com name constraints. Antes da instalação, o `openssl verify` de um certificado emitido por ela falhava. Depois do `update-ca-certificates` passou, e o `curl` a um `openssl s_server` com esse certificado devolveu 200. Depois da remoção voltou a falhar, o `curl` não completou o handshake (código 000) e `/etc/ssl/certs` ficou sem o link. No banco NSS, o `certutil -L` listou a CA depois da inclusão e nenhuma depois da exclusão.

O Firefox usa o próprio repositório de certificados e não lê o do Windows. O curl do Git Bash usa Schannel, que exige checagem de revogação e recusa uma CA sem CRL com `CERT_TRUST_REVOCATION_STATUS_UNKNOWN`. Por isso o `smoke.sh` passa `--ssl-revoke-best-effort`, que não tem efeito nos outros backends.

Medido no dev:

- Com a CA, o handshake passa e o smoke também; sem ela, o curl recusa a conexão.
- A mesma CA emitiu um certificado para `nc-test.example.com`. O cert-manager não confere a constraint, mas o `openssl verify` recusou com `permitted subtree violation`. O de `tasks.dev.localhost` validou.
- Renovação forçada pela condição `Issuing` no status (é o que o `cmctl renew` faz): a revisão foi de 1 para 2, e em menos de 15 s o Traefik já servia o serial novo, com o smoke passando.
- O alerta `CertificateExpiringSoon` (menos de 20 dias de validade) entrou em `pending` com o certificado de teste de 24 h. O ServiceMonitor do cert-manager usa `honorLabels`; sem isso, o label `namespace` da métrica vinha como `cert-manager` em vez do namespace do certificado.
- Abrir a porta com `k3d node edit --port-add` recria o load balancer: 15 de 169 requisições ao prod ficaram sem resposta, por cerca de 7 s.

## Verificação de imagem

Neste repositório, verificação de proveniência é a conferência do atestado SLSA da imagem, aplicada na admissão pelo policy-controller. Admissão é só o webhook do Kubernetes pelo qual o pod passa antes de ser criado. A conferência com `gh attestation verify` na promoção e no `prod-preflight.sh` também é verificação de proveniência, mas roda fora do cluster.

No `tasks-prod`, só sobe pod com imagem que o CI deste repositório construiu e atestou ([ADR 0010](adr/0010-verificacao-de-imagem-no-prod.md)). O policy-controller do Sigstore (chart 0.10.8 com a imagem v0.15.1 fixada por tag e digest em `infra/terraform/values/policy-controller.yaml`; o `renovate.json` cobre essa linha, mas o app do Renovate não está instalado e ela muda à mão) vale só para namespaces com o label `policy.sigstore.dev/include: "true"`, e o `namespace.yaml` do prod é o único que tem. O job `manifests` do CI falha se o label sumir.

| Imagem | Política |
| --- | --- |
| `ghcr.io/<OWNER>/homelab-k8s/tasks-api` | Atestado SLSA de proveniência em formato *bundle*, com certificado do Fulcio emitido para `.github/workflows/ci.yml@refs/heads/main` deste repositório e entrada no Rekor |
| `ghcr.io/<OWNER>/homelab-k8s/postgres` | Mesma regra da API, na `ClusterImagePolicy` `postgres-provenance` ([ADR 0016](adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)). A política não guarda digest: um bump do Postgres não exige `terraform apply`. Na primeira troca, a política vem antes do sync do Argo, porque o StatefulSet apaga o `postgres-0` antes de criar o novo e o pod novo seria barrado; o `prod-preflight.sh` recusa o sync se a política do cluster não cobre o repositório da imagem pedida |
| Qualquer outra | Negada (`no-match-policy: deny`) |
| Qualquer imagem usada como volume (`volumes[].image`) | Negada, mesmo atestada, pela `ValidatingAdmissionPolicy` `deny-image-volumes`: a v0.15.1 do policy-controller só confere as imagens dos containers. A correção entrou na `main` do projeto ([#1976](https://github.com/sigstore/policy-controller/pull/1976)) e ainda não saiu em release |

O `actions/attest` publica o bundle no GHCR com `push-to-registry: true`. O GHCR não tem a API de *referrers* do OCI 1.1, então o bundle fica na tag `sha256-<digest>`, e o policy-controller o encontra pelo caminho do cosign, com `enable-oci11` desligado. Ligada, essa flag faz a v0.15.1 aceitar como atestado um *referrer* `in-toto` sem verificar a assinatura; num registry local, uma imagem com um DSSE de assinatura inválida passou com a flag ligada e foi negada com ela desligada ([ADR 0010](adr/0010-verificacao-de-imagem-no-prod.md)).

Medido com pods em `--dry-run=server`, que passam pela admissão sem criar nada:

- A imagem que roda no prod foi admitida. Trocando a identidade exigida para `@refs/heads/nope`, a mesma imagem foi negada com `no matching CertificateIdentity found`.
- `sha-9484d6d`, uma imagem antiga do próprio CI sem bundle no registry, foi negada com `no valid bundles exist in registry`. `busybox` foi negada por não ter política.
- Antes da `deny-image-volumes`, um pod com a imagem do prod no container e a `sha-9484d6d` num volume de imagem foi admitido.
- O webhook também cobre `pods/ephemeralcontainers`, o subrecurso que o `kubectl debug` usa. Num pod da API do prod, um container efêmero com busybox foi barrado primeiro pelo Pod Security `restricted`; com o securityContext que o `restricted` exige, o webhook negou `busybox:1.36` por não ser digest e, com o digest, por não ter política.
- Um `rollout restart` da API no prod com a política ligada: 231 requisições pela sonda, nenhuma falha.
- O webhook roda com 2 réplicas, que somavam 204 MiB em 20/12/2026 ([Consumo medido](medicoes.md#consumo-medido)). O PDB do chart exige 1 disponível, e com uma réplica só o drain do nó dela travaria.
- A CRD do chart (0.10.8, app 0.13.1) e a da v0.15.1 têm os mesmos 94 campos em `v1alpha1` e `v1beta1`, então rodar a imagem nova sobre ela não descarta nenhum campo das políticas.

### Quebra de vidro

O webhook tem `failurePolicy: Fail`. Sem ele, nenhum pod novo sobe no prod. Os pods que já rodam continuam, mas HPA, troca de nó e rollout ficam travados, e o status dos pods, Jobs e Deployments do prod para de ser atualizado na API do Kubernetes.

| Situação | O que acontece | Medido |
| --- | --- | --- |
| Webhook fora (0 réplicas) | Criação de pod no prod falha com `no endpoints available for service "webhook"`. A API continua mostrando o último status: um container reiniciado ainda aparecia com o ID antigo 60 s depois | sim, o status no [run 51650069173](https://github.com/theunrealryan/homelab-k8s/actions/runs/51650069173), vermelho de propósito: é o controle, sem o `disable-tuf` |
| Rollback para imagem sem bundle no registry | Negado, como no teste com `sha-9484d6d` | sim |
| Verificação acima do timeout | Com o SBOM assinado também no GHCR, o webhook levou 6,5 s por imagem, contra 3,4 s só com a proveniência. O Deployment tem duas referências à imagem (`api` e o init container `migrate`) e passou dos 10 s padrão: `failed calling webhook "policy.sigstore.dev" ... context deadline exceeded`. O mesmo erro já tinha aparecido no runner do workflow do zero. O timeout dos dois webhooks foi para 25 s (`cosign.webhookTimeoutSeconds`) e o atestado do SBOM fica só no armazenamento de atestados do GitHub | sim, com dry-run da promoção antes e depois |
| Sem internet | O webhook sobe e o status do prod continua sendo atualizado, mas nenhuma imagem é admitida, nem a que já roda. Num webhook que ainda não verificou nada, o erro é `failed to fetch trusted root`; se a raiz já está em memória, é `Get "https://ghcr.io/v2/": ... connection refused`. Conexões abertas antes da queda seguem funcionando até fecharem. Quando a internet volta, a verificação volta sem reiniciar o webhook | sim, a cada `from-scratch`, com `tests/controls/offline.sh` ([run 51652458539](https://github.com/theunrealryan/homelab-k8s/actions/runs/51652458539)); as conexões abertas e o erro do GHCR, com NetworkPolicy de saída no `cosign-system` |

O webhook sobe sem internet porque roda com `disable-tuf` ligado (`webhook.extraArgs` em `infra/terraform/values/policy-controller.yaml`), que adia o download da raiz TUF do início para a primeira verificação ([ADR 0010](adr/0010-verificacao-de-imagem-no-prod.md)).

Se o release do policy-controller for recriado, as políticas somem junto com as CRDs; rode `terraform -chdir=infra/terraform apply -replace=helm_release.image_policies`. Para liberar o prod, tire o label do namespace. Depois do incidente, devolva o label com `kubectl apply -f`:

```bash
kubectl label namespace tasks-prod policy.sigstore.dev/include- --context k3d-homelab
kubectl apply -f k8s/overlays/prod/namespace.yaml --context k3d-homelab
```

Sem o label, um pod de teste no prod passou pelo webhook e foi barrado só pelo Pod Security, que continua valendo. Se o label não voltar, o `NamespaceAdmissionLabelMissing` dispara depois de 30 min ([runbook](runbooks/platform.md#namespaceadmissionlabelmissing)).
