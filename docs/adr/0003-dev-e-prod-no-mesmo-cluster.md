# 0003. Dev e prod no mesmo cluster

Status: Aceita

Data: 2026-12-07

> Atualizada depois (20/12/2026): o host tem 8 threads e 32 GiB de RAM, e a [ADR 0015](0015-cluster-kubeadm-em-vms.md) mediu nele um segundo cluster, com kubeadm em duas VMs do VirtualBox, em 5,2 GiB rodando só o overlay dev. A memória pesou menos do que o Contexto, as Alternativas e as Consequências abaixo estimam, que é a avaliação de 07/12/2026. Esse cluster também não ensaia as mudanças de escopo de cluster citadas nas Consequências: não tem o Terraform nem os add-ons, nem o overlay prod, e roda kubeadm 1.35.12 em vez do K3s do `cluster/k3d.yaml`. O ensaio continua sendo o workflow `bootstrap`.

> Atualizada depois (24/12/2026): a lista de caminhos que fazem o `bootstrap` subir tudo do zero num PR, citada nas Consequências, cresceu. A que vale é a do passo `filter` em `.github/workflows/bootstrap.yml`.

## Contexto

O homelab roda num notebook, com memória dividida com outras cargas. Um cluster k3d com a observabilidade e os dois ambientes usa perto de 3,5 GiB. Essa era a estimativa na hora da decisão. A medição de 20/12/2026, com todos os add-ons, dev e prod rodando, está no [Medições, seção Consumo medido](../medicoes.md#consumo-medido): os containers do k3d somam cerca de 5,2 GiB no `docker stats` (2,88 GiB no control plane, 1,15 GiB e 1,18 GiB nos agents) e os pods somam 2.761 MiB no `kubectl top`.

## Decisão

Dev e prod são namespaces do mesmo cluster (`tasks-dev` e `tasks-prod`), separados por NetworkPolicy, Pod Security Standard `restricted` e Secrets diferentes. Toda mudança de aplicação passa pelo `tasks-dev` e por PR antes do `tasks-prod`.

## Alternativas

- Segundo cluster k3d como staging: resolveria a falta de ambiente anterior para mudanças de escopo de cluster, ao custo de mais memória num notebook que divide a memória com outras cargas. Os workflows `bootstrap` e `upgrade` cobrem esse ensaio com um cluster descartável.

## Consequências

- A sequência dev, PR, prod cobre o que é do namespace: Deployment, configuração, imagem e políticas.
- Os dois ambientes dividem a CPU dos mesmos nós. O `tasks-dev` tem um teto (`k8s/overlays/dev/quota.yaml`): `LimitRange` com limite padrão de 1 CPU por container e `ResourceQuota` de 4 CPUs e 3 GiB de limites somados, para um teste de carga no dev deixar pelo menos metade dos 8 núcleos do host para o prod e a plataforma. Uma rollout da API durante o job de backup cabe no teto; um pod pedindo 3 CPUs é recusado.
- Os dois ambientes dividem também o load balancer do k3d, o nginx em modo `stream` que fica fora do cluster e recebe as portas 8080, 8443 e 6550 (API do Kubernetes). O limite de conexões é dele, não de um namespace: cada conexão de cliente ocupa duas vagas de `worker_connections`, a do cliente e a do upstream. Com o padrão do k3d (1.024 por worker no CI, 1.027 no cluster do notebook), uma carga concentrada num worker esgota o limite perto de 512 clientes, e o dev derrubou assim a entrada do prod. `cluster/k3d.yaml` fixa `settings.workerConnections=8192` em `options.k3d.loadbalancer.configOverrides`.
- O valor só vale na criação do cluster. Um cluster que já existe segue com o antigo até ser recriado ou até o `/etc/confd/values.yaml` do container `k3d-homelab-serverlb` ser editado. O container tem `nofile` 65536 por worker, acima das 8192 conexões, que já somam a do cliente e a do upstream e gastam um descritor cada.
- O teste `tests/ingress/worker-connections.sh` roda no job `e2e`. Ele abre conexões ociosas na 8080 em número maior que a soma do padrão de todos os workers, roda `scripts/smoke.sh` e `kubectl get --raw /readyz` com elas abertas e falha se o nginx registrar `worker_connections are not enough`. No runner, com 4 workers e 1.024 por worker, 2098 conexões geraram o alerta 167 e 88 vezes em dois runs, e o smoke falhou em um deles. Com 8192, 2102 conexões ficaram abertas até o fim do smoke, sem alerta.
- Mudanças de escopo de cluster (versão do K3s, Traefik, add-ons do Terraform, CRDs) não têm ambiente anterior: afetam os dois namespaces ao mesmo tempo. Para elas há dois ensaios. O workflow `bootstrap` roda em todo PR e, quando o PR muda `cluster/k3d.yaml`, `infra/terraform/`, `k8s/`, `scripts/` ou o próprio workflow, sobe do zero, num runner vazio, o cluster, o Terraform e os dois ambientes. Ele vira bloqueante quando o check `from-scratch` entrar nas regras da `main`. O job `e2e` usa o mesmo `cluster/k3d.yaml`, mas não aplica o Terraform. O workflow `upgrade` ensaia a troca: em PR que muda `infra/terraform/`, sobe a plataforma da `main` e aplica a do PR por cima, no mesmo state e com dados no dev e no prod ([Atualização no lugar](../seguranca.md#atualização-no-lugar)). A versão do K3s não passa por ele; quem a ensaia é o `recreate`, que recria o cluster e restaura os dados.
- Um segundo cluster k3d como staging resolveria isso ao custo de cerca de mais 3 GiB de memória pela estimativa original. Pela [medição](../medicoes.md#consumo-medido), um cluster completo ocupa cerca de 5,2 GiB nos containers (20/12/2026).

Reversão: subir um segundo cluster k3d com o `cluster/k3d.yaml` e mover um dos namespaces para ele, reaplicando o overlay correspondente.
