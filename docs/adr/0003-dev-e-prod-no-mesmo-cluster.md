# 0003. Dev e prod no mesmo cluster

## Contexto

O homelab roda num notebook, com memória dividida com outras cargas. Um cluster k3d com a observabilidade e os dois ambientes usa perto de 3,5 GiB.

## Decisão

Dev e prod são namespaces do mesmo cluster (`tasks-dev` e `tasks-prod`), separados por NetworkPolicy, Pod Security Standard `restricted` e Secrets diferentes. Toda mudança de aplicação passa pelo `tasks-dev` e por PR antes do `tasks-prod`.

## Consequências

- A sequência dev, PR, prod cobre o que é do namespace: Deployment, configuração, imagem e políticas.
- Mudanças de escopo de cluster (versão do K3s, Traefik, add-ons do Terraform, CRDs) não têm ambiente anterior: afetam os dois namespaces ao mesmo tempo. Para elas, o ensaio é o job `e2e` do CI, que sobe um cluster descartável com o mesmo `cluster/k3d.yaml`.
- Um segundo cluster k3d como staging resolveria isso ao custo de cerca de mais 3 GiB de memória.
