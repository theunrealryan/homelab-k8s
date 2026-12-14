# 0001. Terraform para os add-ons, Kustomize para a aplicação

> Atualizada depois: a senha do Grafana passou a ser efêmera, gravada por `data_wo`, e não fica mais no state ([ADR 0007](0007-senhas-do-postgres-pelo-terraform-write-only.md)). O prod passou a ser aplicado pelo Argo CD, com sync manual da `main`; o `kubectl apply -k` ficou só no dev ([ADR 0008](0008-argo-cd-so-no-prod-com-sync-manual.md)).

## Contexto

O cluster precisa de dois tipos de coisa: add-ons de terceiros instalados por Helm (kube-prometheus-stack, Loki, Alloy) e a aplicação, que muda a cada PR. As opções avaliadas foram Terraform com os providers `helm` e `kubernetes`, `helm install` manual e um controlador GitOps (Argo CD ou Flux).

## Decisão

Os add-ons ficam no Terraform, com versão de chart fixada em `var.chart_versions` e `.terraform.lock.hcl` versionado. A aplicação fica em Kustomize e é aplicada com `kubectl apply -k`, primeiro no `tasks-dev` e depois no `tasks-prod`.

## Consequências

- Mudança em add-on passa por `terraform plan`, que mostra o diff antes de aplicar.
- Não existe reconciliação contínua: uma alteração feita direto no cluster só aparece no próximo `plan` (add-ons) ou no próximo `apply` (aplicação).
- O state do Terraform é local e guarda a senha do Grafana gerada pelo `random_password`. Ele fica fora do Git pelo `.gitignore`.
- O Helm não atualiza CRDs em `upgrade`. Subir a versão do kube-prometheus-stack exige aplicar as CRDs da versão nova antes.
- Trocar o `kubectl apply` da aplicação por Argo CD ou Flux é o próximo passo natural e não exige mudar os overlays.
