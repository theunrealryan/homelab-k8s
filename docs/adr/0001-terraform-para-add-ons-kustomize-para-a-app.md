# 0001. Terraform para os add-ons, Kustomize para a aplicação

Status: Substituída em parte pela [ADR 0007](0007-senhas-do-postgres-pelo-terraform-write-only.md) (senha do Grafana fora do state) e pela [ADR 0008](0008-argo-cd-so-no-prod-com-sync-manual.md) (prod aplicado pelo Argo CD)

Data: 2026-12-07

> Atualizada depois: a senha do Grafana passou a ser efêmera, gravada por `data_wo`, e não fica mais no state ([ADR 0007](0007-senhas-do-postgres-pelo-terraform-write-only.md)). O prod passou a ser aplicado pelo Argo CD, com sync manual da `main`; o `kubectl apply -k` ficou só no dev ([ADR 0008](0008-argo-cd-so-no-prod-com-sync-manual.md)).

## Contexto

O cluster precisa de dois tipos de coisa: add-ons de terceiros instalados por Helm (kube-prometheus-stack, Loki, Alloy) e a aplicação, que muda a cada PR. As opções avaliadas foram Terraform com os providers `helm` e `kubernetes`, `helm install` manual e um controlador GitOps (Argo CD ou Flux).

## Decisão

Os add-ons ficam no Terraform, com versão de chart fixada em `var.chart_versions` e `.terraform.lock.hcl` versionado. A aplicação fica em Kustomize e é aplicada com `kubectl apply -k`, primeiro no `tasks-dev` e depois no `tasks-prod`.

## Alternativas

- `helm install` manual: não adotado porque o Terraform mostra o diff no `terraform plan` antes de aplicar e mantém a versão do chart fixada em `var.chart_versions`.
- Controlador GitOps (Argo CD ou Flux) para a aplicação: a decisão manteve `kubectl apply -k` e deixou o controlador como próximo passo. O prod passou para o Argo CD na [ADR 0008](0008-argo-cd-so-no-prod-com-sync-manual.md).

## Consequências

- Mudança em add-on passa por `terraform plan`, que mostra o diff antes de aplicar.
- Não existe reconciliação contínua. O `plan` mostra o que mudou à mão nos recursos `kubernetes_*`. Nos charts, ele compara versão e values do release e não vê um objeto alterado no cluster; para isso, `helm get manifest <release> -n <namespace> | kubectl diff -f -` ([conferência de todos](../runbooks/recriar-cluster.md#pré-condições)).
- O state do Terraform é local e fica fora do Git pelo `.gitignore`. Na decisão original ele guardava a senha do Grafana gerada pelo `random_password`; desde a [ADR 0007](0007-senhas-do-postgres-pelo-terraform-write-only.md) a senha é efêmera, gravada por `data_wo`, e não entra no state.
- O Helm não atualiza CRDs em `upgrade`. Subir a versão do kube-prometheus-stack exige aplicar as CRDs da versão nova antes, com `helm show crds kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts --version <versão> | kubectl apply --server-side --force-conflicts --context <contexto> -f -`. Sem `--force-conflicts` o servidor recusa o apply (`Apply failed with 2 conflicts`), porque o dono de `.spec.versions` é o provider Helm que instalou o chart.
- Trocar o `kubectl apply` da aplicação por Argo CD ou Flux é o próximo passo natural e não exige mudar os overlays. No prod isso foi feito pela [ADR 0008](0008-argo-cd-so-no-prod-com-sync-manual.md), e o Namespace saiu do overlay do prod.

Reversão: tirar o `helm_release` do add-on do Terraform e instalar o chart por outro caminho (`helm install` ou um controlador GitOps), sem mudar a aplicação em Kustomize.
