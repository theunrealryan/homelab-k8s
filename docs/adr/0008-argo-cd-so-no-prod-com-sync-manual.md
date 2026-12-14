# 0008. Argo CD só no prod, com sync manual da main

## Contexto

O prod era aplicado com `kubectl apply -k` a partir da máquina de quem promovia. Nada impedia aplicar uma branch local que nunca passou por PR, e o cluster não mostrava se o que rodava era igual à `main`. Dev e prod vivem no mesmo cluster ([ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md)) e o dev precisa continuar aceitando `kubectl apply` antes do PR, que é onde a mudança é validada.

## Decisão

Argo CD instalado pelo Terraform (chart `argo-cd` 10.20.9, Argo CD v3.6.6, e `argocd-apps` 2.0.10), com um único Application, `tasks-prod`, que lê `k8s/overlays/prod` da `main`. O dev fica fora do Argo.

- Sync só manual: sem `automated`, sem prune e sem finalizer de cascata no Application. `ServerSideApply=true` e `ServerSideDiff=true`.
- Namespace e StatefulSet do prod com `Prune=false,Delete=false`. Sync waves: Namespace (-1), StatefulSet (1), Deployment (2).
- AppProject `tasks-prod`: só este repositório, só o namespace `tasks-prod`, só `Namespace` entre os recursos de cluster, e `Role`/`RoleBinding` bloqueados.
- AppProject `default` travado, sem repositório, destino ou recurso de cluster permitido.
- `admin` com senha gerada pelo Terraform como valor efêmero: o hash bcrypt vai para o `argocd-secret` e o texto para o Secret `argocd-admin`, os dois por `data_wo`. Anônimo desligado, `policy.default` vazio, exec desligado. Dex, notifications e o controller de ApplicationSet desligados.

| Recurso | Dono |
| --- | --- |
| CRDs e add-ons (Prometheus, Loki, Alloy, Argo CD) | Terraform |
| Secrets da aplicação (`postgres`) e senhas de admin | Terraform, por `data_wo` |
| AppProjects e Application | Terraform, pelo chart `argocd-apps` |
| Manifests do `tasks-prod` | Argo CD, a partir da `main` |
| Manifests do `tasks-dev` | `kubectl apply -k` antes do PR |

## Consequências

- O servidor do Argo cria o AppProject `default` ao subir. O release `argocd-apps` precisou de `take_ownership` para adotá-lo, e o chart omite listas vazias em `projects`, então o merge do Helm manteve os `*`. O `default` passou a ser declarado por `itemTemplates`, que renderiza `sourceRepos: []`, `destinations: []` e `clusterResourceWhitelist: []`, e o projeto ficou vazio.
- `applicationSet.enabled` não existe no chart 10.20.9. O controller de ApplicationSet fica com `replicas: 0`.
- O servidor acrescenta `tls.crt` e `tls.key` ao `argocd-secret`. O `terraform plan` seguinte não mostrou diferença.
- Pela API, uma requisição sem token voltou 401 e o login do `admin` com a senha do Secret funcionou.
- Os pods do Argo usaram cerca de 200 MiB logo depois de subir: controller 126 MiB, server 43, repo-server 27, redis 5.
- O controller mantém as permissões de cluster que o chart dá por padrão. O AppProject limita o que o `tasks-prod` aplica, mas uma conta com acesso de escrita aos Applications pode apontar outro projeto para qualquer namespace.
- O Secret `postgres` do prod fica fora do Application. O Argo não o rastreia, então não o mostra como parte do app nem o remove.
- Sem prune, um recurso removido do Git continua no cluster e aparece fora de sincronia até ser apagado à mão.
- Quem tem acesso ao cluster ainda pode aplicar outra coisa com `kubectl` ou pedir um sync de outra revisão. O controller não desfaz isso sozinho, porque não há *self-heal*.
