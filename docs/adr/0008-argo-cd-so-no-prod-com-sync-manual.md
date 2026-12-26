# 0008. Argo CD só no prod, com sync manual da main

Status: Aceita

Data: 2026-12-13

> Atualizada depois (21/12/2026): o Secret `postgres-api`, com a senha do papel `tasks_app` da API, também é do Terraform e fica fora do Application, como o `postgres` ([ADR 0018](0018-api-com-papel-so-dml.md)).

> Atualizada depois: o dry-run de cada sync manual lista o que o prune tiraria. Se a lista não está vazia, o `prod-sync.sh` para, e o sync só leva `prune: true` com o `--prune`. O Application continua sem `automated` e sem prune na política. O PVC dos backups também leva `Prune=false,Delete=false`. Sem prune, os ConfigMaps gerados pelo kustomize com hash antigo ficavam no cluster e deixavam o Application `OutOfSync`. Mais tarde, nenhuma das duas Roles ficou com `delete` em PVC (`argocd_undeletable_resources` no `argocd.tf`): o `delete` do server, na lista abaixo, vale para todos os tipos menos PVC. O que isso segura e o que não segura está em [Entrega, seção Argo CD](../entrega.md#argo-cd).

## Contexto

O prod era aplicado com `kubectl apply -k` a partir da máquina de quem promovia. Nada impedia aplicar uma branch local que nunca passou por PR, e o cluster não mostrava se o que rodava era igual à `main`. Dev e prod vivem no mesmo cluster ([ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md)) e o dev precisa continuar aceitando `kubectl apply` antes do PR, que é onde a mudança é validada.

## Decisão

Argo CD instalado pelo Terraform (chart `argo-cd` 10.20.13, Argo CD v3.6.7, e `argocd-apps` 2.0.10), com um único Application, `tasks-prod`, que lê `k8s/overlays/prod` da `main`. O dev fica fora do Argo.

- Sync só manual: sem `automated`, sem prune e sem finalizer de cascata no Application. `ServerSideApply=true` e `ServerSideDiff=true`.
- StatefulSet do prod com `Prune=false,Delete=false`. Sync waves: StatefulSet (1), Deployment (2).
- Controller e server sem ClusterRole (`createClusterRoles: false`). O Secret do cluster `in-cluster` limita o Argo a `namespaces: tasks-prod` com `clusterResources: "false"`, e o Terraform cria Roles só no `tasks-prod`, as duas sobre a mesma lista de tipos que o app usa (`argocd_managed_resources` no `argocd.tf`), sem `secrets`, `serviceaccounts` nem RBAC: leitura e escrita para o controller; `get`, `patch` e `delete` para o server, mais eventos e logs. Com `resource.respectRBAC: normal` no `argocd-cm`, o controller deixa de observar os tipos que não pode listar. O Argo já esconde o conteúdo dos Secrets na interface, e nenhum dos dois precisa lê-los.
- O Namespace `tasks-prod` fica fora do Argo. Ele sai do overlay do prod e é criado por `kubectl apply -f k8s/overlays/prod/namespace.yaml` antes do Terraform.
- AppProject `tasks-prod`: só este repositório, só o namespace `tasks-prod`, nenhum recurso de cluster, e `Role`/`RoleBinding` bloqueados.
- AppProject `default` travado, sem repositório, destino ou recurso de cluster permitido.
- `admin` com senha gerada pelo Terraform como valor efêmero: o hash bcrypt vai para o `argocd-secret` e o texto para o Secret `argocd-admin`, os dois por `data_wo`. Anônimo desligado, `policy.default` vazio, exec desligado. Dex, notifications e o controller de ApplicationSet desligados.

| Recurso | Dono |
| --- | --- |
| CRDs e add-ons (Prometheus, Loki, Alloy, Argo CD) | Terraform |
| Secrets da aplicação (`postgres`) e senhas de admin | Terraform, por `data_wo` |
| AppProjects e Application | Terraform, pelo chart `argocd-apps` |
| Roles do Argo CD no `tasks-prod` | Terraform |
| Namespaces `tasks-dev` e `tasks-prod` | `kubectl apply -f` do `namespace.yaml` de cada overlay |
| Manifests do `tasks-prod` | Argo CD, a partir da `main` |
| Manifests do `tasks-dev` | `kubectl apply -k` antes do PR |

## Alternativas

- Sync automático (`automated`) com `selfHeal`: não adotado. A promoção para o prod é um PR com `newTag` e `digest` ([Entrega, seção Promover de dev para prod](../entrega.md#promover-de-dev-para-prod)), e o sync da `main` é um passo deliberado depois do merge. Com `automated`, o merge já aplicaria no cluster. A ausência de *self-heal* está registrada nas consequências.
- Flux: o repositório não registra comparação nem medição entre os dois. O Argo CD foi escolhido pela interface e pela API que a [seção Argo CD de Entrega](../entrega.md#argo-cd) usa: interface por port-forward e manifesto, logs e árvore do app pela API.
- Manter `kubectl apply -k` no prod: era o estado anterior, em que nada impedia aplicar uma branch local que nunca passou por PR, e o cluster não mostrava se o que rodava era igual à `main`.

## Consequências

- O servidor do Argo cria o AppProject `default` ao subir. O release `argocd-apps` precisou de `take_ownership` para adotá-lo, e o chart omite listas vazias em `projects`, então o merge do Helm manteve os `*`. O `default` passou a ser declarado por `itemTemplates`, que renderiza `sourceRepos: []`, `destinations: []` e `clusterResourceWhitelist: []`, e o projeto ficou vazio.
- `applicationSet.enabled` não existe no chart 10.20.13. O controller de ApplicationSet fica com `replicas: 0`.
- O servidor acrescenta `tls.crt` e `tls.key` ao `argocd-secret`. O `terraform plan` seguinte não mostrou diferença.
- Pela API, uma requisição sem token voltou 401 e o login do `admin` com a senha do Secret funcionou.
- Os pods do Argo usaram cerca de 200 MiB logo depois de subir: controller 126 MiB, server 43, repo-server 27, redis 5.
- Com `createClusterRoles: false`, o chart não criou nenhuma ClusterRole. Por `kubectl auth can-i` com os dois ServiceAccounts: o controller lista e altera recursos no `tasks-prod`, e nenhum dos dois lê nada em `tasks-dev` ou `monitoring`, cria namespace ou mexe em ClusterRole. O log do controller não teve erro de permissão nem de cache depois do restart.
- Enquanto o overlay do prod ainda tinha o Namespace, o app ficou com `ComparisonError`: `cluster level Namespace "tasks-prod" can not be managed when in namespaced mode`. Por isso o Namespace saiu do overlay.
- O Role do controller começou com `*` em grupos, recursos e verbos dentro do `tasks-prod`, o que incluía ler o Secret `postgres`, criar `Role`, `RoleBinding`, `pods/exec` e tokens de ServiceAccount. Restrito em 14/12/2026 à lista de tipos do app. Medido por `kubectl auth can-i` com o ServiceAccount do controller: `list secrets`, `list serviceaccounts`, `list roles`, `create pods/exec` e `create serviceaccounts/token` dão `no`; `create deployments` e `create statefulsets` dão `yes`. Com isso, o controller não lê o Secret `postgres`, mas chega a ele por um caminho indireto: quem o comprometer pode criar um Deployment com a imagem atestada e montar o Secret nele. Depois do restart do controller, o app ficou `Synced` e `Healthy` com os 21 recursos, o dry-run de sync terminou em `Succeeded` e o log do controller não teve `forbidden`. Um tipo novo no overlay precisa entrar na lista antes do sync.
- Ainda em 14/12/2026, os filhos que o controller só observa (pods, ReplicaSets, ControllerRevisions, Endpoints, EndpointSlices, Jobs e CertificateRequests) saíram da regra de escrita e ficaram com `get`, `list` e `watch` (`argocd_observed_resources`). Por `kubectl auth can-i`: `delete pods`, `patch replicasets` e `create jobs` dão `no`; `watch pods`, `patch deployments` e `create certificates` dão `yes`. O hard refresh e o sync do prod para a `c735691` terminaram sem `forbidden` no log do controller, com o sync em `Succeeded`.
- Ninguém reconcilia os labels do Namespace `tasks-prod` (Pod Security `restricted`). Uma mudança feita à mão não aparece no Argo.
- O Secret `postgres` do prod fica fora do Application. O Argo não o rastreia, então não o mostra como parte do app nem o remove.
- Um recurso removido do Git sai no sync manual seguinte, quando quem promove confere a lista do dry-run e usa o `--prune`; até lá, aparece fora de sincronia. O StatefulSet e o PVC dos backups ficam, por causa do `Prune=false`.
- Quem tem acesso ao cluster ainda pode aplicar outra coisa com `kubectl` ou pedir um sync de outra revisão. O controller não desfaz isso sozinho, porque não há *self-heal*.

Reversão: destruir o Argo CD no Terraform e voltar a aplicar o prod com `kubectl apply -k k8s/overlays/prod`; os recursos já criados continuam no cluster, porque o Application não tem finalizer de cascata.
