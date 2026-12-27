# Entrega: promoção, Argo CD, TLS e verificação de imagem

[Voltar ao README](../README.md)

## Promover de dev para prod

Os dois ambientes vivem no mesmo cluster, em namespaces separados ([ADR 0003](adr/0003-dev-e-prod-no-mesmo-cluster.md)). O `tasks-dev` tem `LimitRange` e `ResourceQuota` (4 CPUs e 3 GiB de limites somados), para um teste de carga no dev não passar de 4 dos 8 vCPUs do notebook. O `LimitRange` põe limite de 1 CPU em todo container do dev que não declara o seu, e o prod não tem limite de CPU ([ADR 0004](adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)): um teste de carga no dev não reproduz o comportamento de CPU do prod. A mudança passa pelo `dev` primeiro, e a `main` só aceita PR com os checks `app`, `manifests`, `terraform` e `e2e` passando:

1. Testar a mudança no `tasks-dev` com um build local, antes do PR. O `homelab-ca.crt` dos comandos vem do cluster: extraia-o com o `kubectl get secret homelab-ca` de [TLS](#tls) se ainda não existir. O `kubectl set image` troca a imagem só até o próximo `kubectl apply -k`, que volta o dev ao que está no Git:

   ```bash
   docker build -t tasks-api:dev app && k3d image import tasks-api:dev -c homelab
   kubectl -n tasks-dev set image deployment/tasks-api migrate=tasks-api:dev api=tasks-api:dev --context k3d-homelab
   kubectl -n tasks-dev rollout status deployment/tasks-api --context k3d-homelab --timeout=180s &&
     bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost homelab-ca.crt
   kubectl apply -k k8s/overlays/dev --context k3d-homelab
   ```

   Sem o `rollout status`, o smoke passa sem testar nada: o pod antigo atende até o novo ficar pronto. Com uma imagem que não existe, ele deu `smoke ok` (26/12/2026).

2. Abrir PR. O CI roda testes com Postgres real, valida os manifests, sobe um K3s descartável com o build do commit, faz o smoke test e um teste de carga curto.
3. Depois do merge, o CI publica a imagem `ghcr.io/<OWNER>/homelab-k8s/tasks-api:sha-<SHA>` e escaneia o digest publicado. Com achado HIGH ou CRITICAL com correção, o job falha e a imagem fica sem atestado. Esse build é outro, e o digest publicado ainda não rodou em lugar nenhum.
4. Abrir o PR de promoção:
   - Conferir a origem da imagem com o [`gh attestation verify`](seguranca.md#segurança): repositório, workflow `ci.yml` e `refs/heads/main`, os mesmos que a política de admissão exige.
   - Atualizar `newTag` e `digest` nos overlays `dev` e `prod`. O digest vem de `docker buildx imagetools inspect <imagem>:sha-<SHA>`, com o SHA do commit de código que o CI publicou. O kubelet usa o digest, então um novo push na mesma tag não muda o que roda. O check `manifests` falha se os dois overlays fixarem imagens diferentes, e o workflow `bootstrap` sobe o cluster do zero com os overlays do PR.
   - Antes do merge, aplicar o overlay dev da branch, esperar o `rollout status` como no passo 1 e rodar o smoke do dev: é ali que o digest publicado roda pela primeira vez.
5. Depois do merge, rodar `bash scripts/slo-gate.sh`, que confere os alertas de SLO disparados no prod pela [ADR 0013](adr/0013-politica-de-orcamento-de-erro.md):

   | Situação | Saída |
   | --- | --- |
   | Queima rápida (`critical`) ou o `TasksApiProbeFailing` da [sonda](observabilidade.md#sonda-do-prod) disparado | Lista o alerta e sai com 1. Se a promoção é a própria correção, `SLO_GATE_REASON="<motivo>"` faz sair com 0, e o motivo vai no PR |
   | A consulta ao Prometheus falha, o Traefik não é coletado ou, sem alerta da sonda, não há requisição do prod medida desde que ele subiu | Sai com 1, e `SLO_GATE_REASON` não libera: sem esse dado nenhum alerta de SLO dispara |
   | Menos de 50 requisições sem erro na última hora e nas últimas 6 h | Avisa e sai com 0; a queima rápida pode não disparar com tão pouco tráfego |
   | Queima lenta (`warning`) | Lista e sai com 0. A promoção segue se a causa for conhecida, estiver registrada no PR e não estiver no que vai ser promovido |

6. Rodar `git fetch origin` e `bash scripts/prod-preflight.sh <SHA do merge da promoção> k3d-homelab data-postgres-0,postgres-backups`. O SHA é o do merge do PR de promoção, o mesmo que vai no `prod-sync.sh`, e não o da imagem do passo 3. O script lê os manifestos com `git show` no repositório local e sai com 1 se:
   - o StatefulSet e o CronJob de backup não têm exatamente uma referência de imagem do Postgres, ou ela não é a do GHCR deste repositório, fixada por digest (a oficial é recusada);
   - a política de admissão do cluster não cobre o repositório dela, ou a `postgres-provenance` não está com `mode: enforce`;
   - o `tasks-prod` está sem o label `policy.sigstore.dev/include=true`, ou tem o `webhooks.knative.dev/exclude`, que desliga a verificação mesmo com o primeiro;
   - o `gh attestation verify` não acha o atestado de proveniência do digest, com a mesma identidade do passo 4;
   - algum PVC do `tasks-prod` está marcado para remoção, ou os PVs dele não são exatamente os dois do comando, `Bound` e com `reclaimPolicy: Retain`, como o `bootstrap.sh` os deixa. Com `Delete`, apagar o PVC apagaria os dados. Para religar um PV `Released`, veja o [runbook de backup](runbooks/backup.md#pvc-do-prod-apagado).
7. Sincronizar o Application `tasks-prod` com o `scripts/prod-sync.sh` no SHA do merge da promoção ([Argo CD](#argo-cd)) e rodar o smoke:

   ```bash
   kubectl -n tasks-prod rollout status deployment/tasks-api --context k3d-homelab
   bash scripts/smoke.sh https://127.0.0.1:8443 tasks.localhost homelab-ca.crt
   ```

Os passos 5 e 6 dependem de quem promove: o `prod-sync.sh` não chama os dois scripts.

### Voltar uma versão

1. Escolher a revisão pelo histórico do Application e rodar o `prod-sync.sh` com ela ([runbook](runbooks/tasks-api.md#volta-para-a-revisão-anterior); com um sync em curso, [Voltar com um sync preso](#voltar-com-um-sync-preso)).
2. Abrir o PR que reverte a promoção. Até o merge dele, o Application aparece `OutOfSync`, o `ArgoAppOutOfSync` dispara depois de 1 h, e um sync da `main` traria a versão com defeito de volta.

Um `kubectl rollout undo` seria desfeito no próximo sync.

No ensaio de 15/12/2026 (UTC), a volta de `sha-ac762aa` para `sha-e150d38` levou 88 s até o rollout terminar, e o avanço de novo, 70 s. Uma sonda em `GET /tasks`, com 0,2 s de pausa entre as requisições, teve 466 respostas 200 e nenhuma falha nas duas trocas.

## Argo CD

O Argo CD gerencia só o `tasks-prod` ([ADR 0008](adr/0008-argo-cd-so-no-prod-com-sync-manual.md)). O Application lê `k8s/overlays/prod` da `main` e nunca sincroniza sozinho: sem `automated` e sem finalizer de cascata. O prune não fica na política do Application: o dry-run do `prod-sync.sh` lista o que sairia, e o sync só remove com `--prune`. O StatefulSet e o PVC dos backups levam `Prune=false,Delete=false`.

O Argo roda sem ClusterRole e enxerga só o `tasks-prod`, sem recursos de cluster. Por isso o Namespace fica fora do app e é criado com `kubectl apply -f`. As duas contas têm Roles sobre os tipos de `argocd_managed_resources`, no `argocd.tf`, sem Secrets, ServiceAccounts nem RBAC:

| Conta | O que pode |
| --- | --- |
| `argocd-application-controller` | Escrever nos tipos que o overlay aplica, sem apagar PVC (`argocd_undeletable_resources`). Nos filhos que ele só observa (`argocd_observed_resources`: pods, ReplicaSets, Jobs e outros), só `get`, `list` e `watch` |
| `argocd-server` (interface e API) | `get` e `patch` nos tipos que o app usa, e `delete` em todos eles menos PVC. Sem ler Secrets do `tasks-prod`, manifesto, logs e árvore do app respondem 200 pela API |

O AppProject `tasks-prod` aceita só este repositório e só esse namespace, e bloqueia `Role` e `RoleBinding`; o projeto `default` não permite nada.

O que protege os PVCs do prod, e até onde:

- Nenhuma das duas contas tem `delete` em PVC, e as duas têm `patch` (conferido em 20/12/2026). Para repetir, passe a conta no `--as`; sem ele, o comando usa a identidade do kubeconfig, que é admin, e responde `yes`:

  ```bash
  kubectl auth can-i delete persistentvolumeclaims -n tasks-prod --as=system:serviceaccount:argocd:argocd-server --context k3d-homelab
  ```

- Isso segura o clique errado. Alguém decidido ainda consegue levar o Kubernetes a apagar o volume, com `patch` e `delete` no StatefulSet ou com `patch` nos `ownerReferences` de um PVC.
- Todo PVC do overlay precisa de `Prune=false`; sem a anotação, o prune de um PVC tirado do Git tentaria um delete que o RBAC nega, e o sync falharia. O PVC de dados do Postgres vem do `volumeClaimTemplates` do StatefulSet, e o Argo não o rastreia.
- As opções de sync `Replace=true` e `Force=true` apagam antes de recriar e falhariam em PVC; nenhuma está em uso.

A UI não tem Ingress. Para abrir, faça um port-forward, que prende o terminal, e entre como `admin` em https://localhost:8081 (certificado autoassinado):

```bash
kubectl port-forward svc/argocd-server -n argocd 8081:443 --context k3d-homelab
```

Em outro terminal, este comando mostra como ler a senha:

```bash
terraform -chdir=infra/terraform output -raw argocd_admin_password_command
```

A senha é gerada no apply e fica fora do state. Para trocá-la, suba o default de `argocd_admin_password_revision` em `infra/terraform/variables.tf` num PR e, depois do merge, siga [Troca de senha](runbooks/platform.md#troca-de-senha): a senha está em dois Secrets, e o servidor precisa reiniciar.

O sync manual também sai pelo `scripts/prod-sync.sh`, sem a CLI do Argo. Primeiro só o dry-run, depois de verdade:

```bash
git fetch origin && sha=$(git rev-parse origin/main)
bash scripts/prod-sync.sh "$sha" --dry-run
bash scripts/prod-sync.sh "$sha"
```

- O script exige o SHA completo de um merge na `main`, e recusa o de um commit do PR, que pode mudar NetworkPolicies e comandos sem ter passado pelos checks do merge. A volta para uma revisão antiga da `main` continua valendo. `--unmerged` pula essa conferência e serve aos testes do CI, que sincronizam a ponta do PR. Com o SHA no lugar de `main`, o dry-run, o sync e o registro em `status.operationState.syncResult.revision` apontam para o mesmo commit mesmo que outro PR entre no meio.
- Ele mostra o que o prune removeria e, sem `--dry-run`, repete o dry-run e segue para o sync. Se o dry-run lista alguma remoção, ele para antes do sync: confira a lista e rode de novo com `--prune`.
- Cada pedido leva um identificador em `operation.info`, e o script só aceita a operação com esse identificador, em `Succeeded` e no SHA pedido, porque o `operationState` guarda a última operação, mesmo de outro dia. Se a operação de outra pessoa começa antes, ele sai na hora e diz de quem é.
- Sem resultado em 180 s no dry-run ou 900 s no sync (`DRY_RUN_LIMIT_S` e `SYNC_LIMIT_S`), ele sai com 1, avisa que a operação continua no Argo CD e mostra o comando para olhar. Uma leitura que falha no meio não encerra a espera.

Antes do sync, `kubectl diff -k k8s/overlays/prod --context k3d-homelab` mostra o que vai mudar. Se o prod passar a usar um tipo de CRD instalado depois que o controller subiu, reinicie o `argocd-application-controller` antes: o *server-side diff* não conhece o schema e a sync falha com `unable to resolve parseableType`.

Sobre o estado do Application:

- `ArgoAppOutOfSync` avisa quando ele fica fora de `Synced` por mais de 1 h: falta o sync depois de um merge, alguém mudou o cluster à mão ou o Argo não conseguiu comparar com a `main` (`Unknown`). Esse, o `ArgoAppUnhealthy` e o `ArgoMetricsAbsent` têm os comandos no [runbook](runbooks/platform.md#argoappoutofsync).
- Um recurso criado à mão no `tasks-prod`, sem a marca de rastreio do Argo, aparece como condição no Application (`orphanedResources.warn`). Só entram os tipos que o controller enxerga, então Secrets e ServiceAccounts ficam de fora.
- Um recurso que o Argo criou e que saiu do Git continua rastreado e deixa o Application `OutOfSync` até um sync com `--prune`. Em 14/12/2026, três ConfigMaps gerados sobraram assim; o sync com prune apagou só os três, entre 24 recursos, e o StatefulSet, o CronJob e os dois PVCs continuaram no lugar.
- O prod não recebe mais `kubectl apply`: o Argo aplica com *server-side apply*, e a anotação `last-applied-configuration` do `kubectl` fica desatualizada.

### Voltar com um sync preso

Os comandos estão no [runbook](runbooks/tasks-api.md#volta-com-um-sync-preso). O que eles contornam:

- Com uma operação em `Running`, o Argo CD v3.6.7 ignora um pedido novo e o apaga quando ela termina, sem erro. Se o sync quebrou o Postgres do prod, a operação espera o StatefulSet ficar saudável e não deixa a volta começar.
- Por isso o `prod-sync.sh` recusa o pedido e mostra a revisão em curso, há quanto tempo ela roda e o recurso que a segura. Com `--terminate=<início>`, o valor que a recusa mostra, ele confere que a operação ainda é a mesma, encerra do mesmo jeito que o botão *Terminate* da UI, espera até 120 s pelo fim e só então faz o dry-run e o sync.
- Se o `postgres-0` está quebrado, voltar o template não basta: o StatefulSet espera o pod quebrado ficar pronto antes de trocá-lo ([Forced rollback](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/#forced-rollback)). O script avisa e continua esperando enquanto você apaga o pod em outro terminal. O volume de dados é do PVC e fica. Se o PVC `data-postgres-0` está marcado para remoção, o script avisa para não apagar o pod, porque só ele mantém o PVC.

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

O cert-manager (v1.22.0, instalado pelo Terraform em `tls.tf`) emite os certificados do Ingress a partir de uma CA local ([ADR 0009](adr/0009-tls-com-ca-local-na-porta-8443.md)). A CA vale 10 anos, mantém a mesma chave na renovação (`rotationPolicy: Never`) e tem *name constraints* críticas: só vale para `localhost` e seus subdomínios, `127.0.0.0/8` e `::1`. Quem confere a constraint é o cliente que valida a cadeia; o cert-manager emite fora dela. Cada ambiente tem um Certificate de 90 dias para o próprio host, renovado 30 dias antes do fim.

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

Os comandos do Linux foram rodados num container Ubuntu 24.04 descartável, com uma CA de teste de mesmo nome e com name constraints: o `openssl verify` de um certificado dela só passou entre a instalação e a remoção, e o `curl` conectou depois da primeira e deixou de conectar depois da segunda. No banco NSS, a conferência foi pela lista do `certutil -L`.

O Firefox tem o próprio repositório de certificados e, desde a versão 120, também aceita por padrão as CAs instaladas no Windows e no macOS. O curl do Git Bash usa Schannel, que exige checagem de revogação e recusa uma CA sem CRL com `CERT_TRUST_REVOCATION_STATUS_UNKNOWN`. Por isso o `smoke.sh` passa `--ssl-revoke-best-effort`, que não tem efeito nos outros backends.

No dev, sem a CA o curl recusa a conexão. O alerta `CertificateExpiringSoon` (menos de 20 dias de validade) entrou em `pending` com um certificado de teste de 24 h. A renovação forçada, o certificado fora da constraint e as 15 de 169 requisições sem resposta ao abrir a porta 8443 estão nas [consequências da ADR 0009](adr/0009-tls-com-ca-local-na-porta-8443.md#consequências).

## Verificação de imagem

Aqui, verificação de proveniência é a conferência do atestado SLSA da imagem. O policy-controller a aplica na admissão, o webhook do Kubernetes pelo qual o pod passa antes de ser criado. O `gh attestation verify` da promoção e do `prod-preflight.sh` faz a mesma conferência fora do cluster.

No `tasks-prod`, só sobe pod com imagem que o CI deste repositório construiu e atestou ([ADR 0010](adr/0010-verificacao-de-imagem-no-prod.md)). O policy-controller do Sigstore vale só para namespaces com o label `policy.sigstore.dev/include: "true"`, e o `namespace.yaml` do prod é o único que tem. O job `manifests` do CI falha se o label sumir. O chart é o 0.10.8 com a imagem v0.15.1, fixada por tag e digest em `infra/terraform/values/policy-controller.yaml` e trocada à mão enquanto o app do Renovate não está instalado.

| Imagem | Política |
| --- | --- |
| `ghcr.io/<OWNER>/homelab-k8s/tasks-api` | Atestado SLSA de proveniência em formato *bundle*, com certificado do Fulcio emitido para `.github/workflows/ci.yml@refs/heads/main` deste repositório e entrada no Rekor |
| `ghcr.io/<OWNER>/homelab-k8s/postgres` | Mesma regra da API, na `ClusterImagePolicy` `postgres-provenance` ([ADR 0016](adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)). A política não guarda digest: um bump do Postgres não exige `terraform apply`. Na primeira troca, a política vem antes do sync do Argo, porque o StatefulSet apaga o `postgres-0` antes de criar o novo, e o pod novo seria barrado |
| Qualquer outra | Negada (`no-match-policy: deny`) |
| Qualquer imagem usada como volume (`volumes[].image`) | Negada, mesmo atestada, pela `ValidatingAdmissionPolicy` `deny-image-volumes`: a v0.15.1 do policy-controller só confere as imagens dos containers. A correção entrou na `main` do projeto ([#1976](https://github.com/sigstore/policy-controller/pull/1976)) e ainda não saiu em release |

O `actions/attest` publica o bundle no GHCR com `push-to-registry: true`. O GHCR não tem a API de *referrers* do OCI 1.1, então o bundle fica na tag `sha256-<digest>`, e o policy-controller o encontra pelo caminho do cosign, com `enable-oci11` desligado. Ligada, essa flag faz a v0.15.1 aceitar como atestado um *referrer* `in-toto` sem verificar a assinatura.

O teste dessa flag, as imagens admitidas e negadas em `--dry-run=server` e a comparação das CRDs estão nas [consequências da ADR 0010](adr/0010-verificacao-de-imagem-no-prod.md#consequências). Medido só aqui:

- O webhook também cobre `pods/ephemeralcontainers`, o subrecurso que o `kubectl debug` usa. Num pod da API do prod, um container efêmero com busybox foi barrado primeiro pelo Pod Security `restricted`; com o securityContext que o `restricted` exige, o webhook negou `busybox:1.36` por não ser digest e, com o digest, por não ter política.
- Um `rollout restart` da API no prod com a política ligada: 231 requisições pela sonda, nenhuma falha.

### Quebra de vidro

O webhook tem `failurePolicy: Fail`. Sem ele, nenhum pod novo sobe no prod. Os pods que já rodam continuam, mas HPA, troca de nó e rollout ficam travados, e o status dos pods e dos controladores deles (Deployments, StatefulSets, Jobs) para de ser atualizado na API do Kubernetes. As quatro situações foram medidas:

| Situação | O que acontece |
| --- | --- |
| Webhook fora (0 réplicas) | Criação de pod no prod falha com `no endpoints available for service "webhook"`. A API continua mostrando o último status: um container reiniciado ainda aparecia com o ID antigo 60 s depois ([run 51650069173](https://github.com/theunrealryan/homelab-k8s/actions/runs/51650069173), vermelho de propósito: é o controle, sem o `disable-tuf`) |
| Rollback para imagem sem bundle no registry | Negado, como a `sha-9484d6d`, uma imagem antiga do próprio CI, sem bundle |
| Verificação acima do timeout | `failed calling webhook "policy.sigstore.dev" ... context deadline exceeded`. Aconteceu com o SBOM assinado também no GHCR: 6,5 s por imagem, contra 3,4 s só com a proveniência, e o Deployment tem duas referências à imagem (`api` e `migrate`), acima dos 10 s padrão. O mesmo erro já tinha aparecido no runner do workflow do zero. O timeout dos dois webhooks foi para 25 s (`cosign.webhookTimeoutSeconds`), e o atestado do SBOM fica só no GitHub |
| Sem internet | O webhook sobe e o status do prod continua sendo atualizado, mas nenhuma imagem é admitida, nem a que já roda: `failed to fetch trusted root` num webhook que ainda não verificou nada, ou `Get "https://ghcr.io/v2/": ... connection refused` com a raiz já em memória. Conexões abertas antes da queda seguem funcionando até fecharem. Quando a internet volta, a verificação volta sem reiniciar o webhook. Conferido a cada `from-scratch` pelo `tests/controls/offline.sh` ([run 51652458539](https://github.com/theunrealryan/homelab-k8s/actions/runs/51652458539)); as conexões abertas e o erro do GHCR, à mão, com NetworkPolicy de saída no `cosign-system` |

O webhook sobe sem internet porque roda com `disable-tuf`, que adia o download da raiz TUF para a primeira verificação ([ADR 0010](adr/0010-verificacao-de-imagem-no-prod.md)).

Se o release do policy-controller for recriado, as políticas somem junto com as CRDs; rode `terraform -chdir=infra/terraform apply -replace=helm_release.image_policies`. Para liberar o prod, tire o label do namespace:

```bash
kubectl label namespace tasks-prod policy.sigstore.dev/include- --context k3d-homelab
```

Devolva o label com os pods prontos e o webhook de pé:

```bash
kubectl apply -f k8s/overlays/prod/namespace.yaml --context k3d-homelab
```

Sem o label, um pod de teste no prod passou pelo webhook e foi barrado só pelo Pod Security, que continua valendo. Se o label não voltar, o `NamespaceAdmissionLabelMissing` dispara depois de 30 min ([runbook](runbooks/platform.md#namespaceadmissionlabelmissing)).
