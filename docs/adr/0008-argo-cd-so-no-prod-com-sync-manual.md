# 0008. Argo CD só no prod, com sync manual da main

Status: Aceita

Data: 2026-12-13

## Contexto

O prod era aplicado com `kubectl apply -k` a partir da máquina de quem promovia. Nada impedia aplicar uma branch local que nunca passou por PR, e o cluster não mostrava se o que rodava era igual à `main`. Dev e prod vivem no mesmo cluster ([ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md)) e o dev precisa continuar aceitando `kubectl apply` antes do PR, que é onde a mudança é validada.

## Decisão

Argo CD instalado pelo Terraform (chart `argo-cd` 10.20.9, Argo CD v3.6.6, e `argocd-apps` 2.0.10), com um único Application, `tasks-prod`, que lê `k8s/overlays/prod` da `main`. O dev fica fora do Argo.

- Sync só manual: sem `automated`, sem prune e sem finalizer de cascata no Application. `ServerSideApply=true` e `ServerSideDiff=true`.
- StatefulSet do prod com `Prune=false,Delete=false`. Sync waves: StatefulSet (1), Deployment (2).
- Controller e server sem ClusterRole (`createClusterRoles: false`). O Secret do cluster `in-cluster` limita o Argo a `namespaces: tasks-prod` com `clusterResources: "false"`, e o Terraform cria Roles só no `tasks-prod`: tudo para o controller; `get`, `patch` e `delete` para o server, mais eventos e logs. O server recebe esses verbos só nos tipos que o app usa, listados no `argocd.tf`, sem `secrets` nem RBAC: o Argo já esconde o conteúdo dos Secrets na interface, e o server não precisa lê-los.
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

- Sync automático (`automated`) com `selfHeal`: não adotado. A promoção para o prod é um PR com `newTag` e `digest` ([README, seção Promover de dev para prod](../../README.md#promover-de-dev-para-prod)), e o sync da `main` é um passo deliberado depois do merge. Com `automated`, o merge já aplicaria no cluster. A ausência de *self-heal* está registrada nas consequências.
- Flux: o repositório não registra comparação nem medição entre os dois. O Argo CD foi escolhido pela interface e pela API que o [README, seção Argo CD](../../README.md#argo-cd) usa: interface por port-forward e manifesto, logs e árvore do app pela API.
- Manter `kubectl apply -k` no prod: era o estado anterior, em que nada impedia aplicar uma branch local que nunca passou por PR, e o cluster não mostrava se o que rodava era igual à `main`.

## Consequências

- O servidor do Argo cria o AppProject `default` ao subir. O release `argocd-apps` precisou de `take_ownership` para adotá-lo, e o chart omite listas vazias em `projects`, então o merge do Helm manteve os `*`. O `default` passou a ser declarado por `itemTemplates`, que renderiza `sourceRepos: []`, `destinations: []` e `clusterResourceWhitelist: []`, e o projeto ficou vazio.
- `applicationSet.enabled` não existe no chart 10.20.9. O controller de ApplicationSet fica com `replicas: 0`.
- O servidor acrescenta `tls.crt` e `tls.key` ao `argocd-secret`. O `terraform plan` seguinte não mostrou diferença.
- Pela API, uma requisição sem token voltou 401 e o login do `admin` com a senha do Secret funcionou.
- Os pods do Argo usaram cerca de 200 MiB logo depois de subir: controller 126 MiB, server 43, repo-server 27, redis 5.
- Com `createClusterRoles: false`, o chart não criou nenhuma ClusterRole. Por `kubectl auth can-i` com os dois ServiceAccounts: o controller lista e altera recursos no `tasks-prod`, e nenhum dos dois lê nada em `tasks-dev` ou `monitoring`, cria namespace ou mexe em ClusterRole. O log do controller não teve erro de permissão nem de cache depois do restart.
- Enquanto o overlay do prod ainda tinha o Namespace, o app ficou com `ComparisonError`: `cluster level Namespace "tasks-prod" can not be managed when in namespaced mode`. Por isso o Namespace saiu do overlay.
- O Role do controller dá tudo dentro do `tasks-prod`, inclusive `Role` e `RoleBinding`. O bloqueio desses tipos fica com o AppProject.
- Ninguém reconcilia os labels do Namespace `tasks-prod` (Pod Security `restricted`). Uma mudança feita à mão não aparece no Argo.
- O Secret `postgres` do prod fica fora do Application. O Argo não o rastreia, então não o mostra como parte do app nem o remove.
- Sem prune, um recurso removido do Git continua no cluster e aparece fora de sincronia até ser apagado à mão.
- Quem tem acesso ao cluster ainda pode aplicar outra coisa com `kubectl` ou pedir um sync de outra revisão. O controller não desfaz isso sozinho, porque não há *self-heal*.

Reversão: destruir o Argo CD no Terraform e voltar a aplicar o prod com `kubectl apply -k k8s/overlays/prod`; os recursos já criados continuam no cluster, porque o Application não tem finalizer de cascata.
