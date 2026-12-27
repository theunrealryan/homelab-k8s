# homelab-k8s

[![ci](https://github.com/theunrealryan/homelab-k8s/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/theunrealryan/homelab-k8s/actions/workflows/ci.yml)

Homelab pessoal de Kubernetes. Ele roda a API de tarefas do [devops-api-flask](https://github.com/theunrealryan/devops-api-flask), que antes ficava em Docker Swarm, num cluster K3s criado com k3d. Dev e prod são namespaces do mesmo cluster, com Kustomize, Terraform, Argo CD, Prometheus, Loki e Grafana.

O devops-api-flask foi o sandbox que montei num estágio de DevOps (jun a nov/2025). Este repositório é a continuação pessoal dele.

## Arquitetura

![Diagrama de arquitetura: o GitHub e o Actions publicam a imagem no GHCR. O cluster k3d tem os namespaces tasks-dev e tasks-prod, Traefik, Argo CD, cert-manager, policy-controller e monitoring. O backup cifrado com age sai do cluster para uma pasta no host.](docs/img/arquitetura.png)

| Componente | O que faz | Onde está configurado |
| --- | --- | --- |
| K3s em k3d | Cluster com 1 server e 2 agents, em containers Docker, criado pelo `scripts/bootstrap.sh` | `cluster/k3d.yaml` |
| API e Postgres | API Flask e Postgres 18 em StatefulSet, em `tasks-dev` e `tasks-prod`; a API conecta com um papel só com DML | `app/`, `k8s/base/`, `k8s/overlays/` |
| Traefik e cert-manager | Ingress `*.localhost`: a API com TLS de uma CA local, o Grafana em HTTP | `k8s/components/tls/`, `infra/terraform/tls.tf` |
| Terraform | Atua só dentro do cluster: add-ons por Helm, Secrets write-only e Argo CD. Sem `local-exec` nem provisioner, e o state é local | `infra/terraform/` |
| Argo CD | Entrega o prod com sync manual da `main` | `infra/terraform/argocd.tf` |
| GitHub Actions e GHCR | Testa, publica a imagem, gera SBOM e atestado SLSA | `.github/workflows/ci.yml`, `images/postgres/` |
| policy-controller | Webhook de admissão que aplica a verificação de proveniência: no prod, só passa imagem com atestado do CI | `infra/terraform/policy.tf` |
| Prometheus, Loki e Grafana | Métricas, SLOs com burn rate, logs e alertas | `infra/terraform/main.tf`, `infra/terraform/alerting.tf` |
| Backup | CronJob diário que prova o restore, e cópia cifrada com age | `k8s/base/`, `scripts/backup.sh`, `scripts/offsite-backup.sh` |

Helm instala os componentes de terceiros e os charts locais, e Kustomize cuida da aplicação, com overlays de dev e prod sem template ([ADR 0001](docs/adr/0001-terraform-para-add-ons-kustomize-para-a-app.md)). São deste repositório o código da API, a imagem do Postgres, os manifests, o Terraform, os charts da CA local e das políticas de imagem, o dashboard e os alertas próprios, os scripts de operação e os testes. Os outros componentes são ferramentas prontas, com a configuração daqui. Por que a API, os manifests e o GitOps ficam no mesmo repositório: [ADR 0017](docs/adr/0017-repositorio-unico-para-app-e-gitops.md).

## Fluxo de entrega

![Fluxo de entrega em 14 etapas: teste local no dev, pull request, CI, merge na main, build e scan da imagem, SBOM e atestado, PR de promoção, teste no dev, slo-gate e preflight, sync manual no Argo CD, admissão e rollout no tasks-prod.](docs/img/fluxo-entrega.png)

- Antes do PR, testo a mudança no `tasks-dev` com `docker build` e `k3d image import`.
- O PR exige commits assinados e os checks `app`, `manifests`, `terraform` e `e2e`.
- Na `main`, o CI publica a imagem no GHCR, roda o Trivy no digest e gera o SBOM e o atestado de proveniência.
- A promoção é um PR manual que fixa `tag@digest` nos overlays, testado no dev. Antes do sync, quem promove roda o `slo-gate.sh` e o `prod-preflight.sh`, que conferem o estado do prod, e o sync no Argo CD é manual, no SHA do merge.
- Para voltar, o `prod-sync.sh` roda com a revisão anterior; no ensaio, levou 88 s ([Voltar uma versão](docs/entrega.md#voltar-uma-versão)).
- No `tasks-prod`, a verificação de proveniência é aplicada na admissão pelo policy-controller, que nega a imagem sem o atestado do `ci.yml` na `main`.

O job `from-scratch` do workflow `bootstrap` sobe tudo num runner vazio quando a mudança toca o cluster, o Terraform, os manifests, os scripts ou os testes deles ([um run completo](https://github.com/theunrealryan/homelab-k8s/actions/runs/51928932655), de 15 min, em 26/12/2026; na [lista de runs da `main`](https://github.com/theunrealryan/homelab-k8s/actions/workflows/bootstrap.yml?query=branch%3Amain), os de poucos segundos são de mudanças fora desses caminhos). Há também um cron semanal, sem nenhuma execução até 26/12/2026. O `from-scratch` ainda não é check obrigatório. Detalhes em [Entrega](docs/entrega.md).

Quando o PR muda o Terraform, o workflow `upgrade` ensaia a troca: sobe a plataforma da `main`, aplica a do PR por cima e mede quantos segundos o prod fica sem responder ([Atualização no lugar](docs/seguranca.md#atualização-no-lugar)).

O CI também testa o contrato da API com fuzz (Schemathesis contra o `openapi.yaml`), faz o upgrade da imagem promovida e derruba o Postgres sob carga a cada PR, e confere no `from-scratch` a recuperação do banco do dev a um ponto no tempo, com WAL arquivado. Os jobs estão em [Segurança e CI](docs/seguranca.md#ci).

## A API sob carga

![Painel Tasks API do Grafana no tasks-prod, em 20/12/2026, das 12:45 às 13:50 UTC: cinco picos de 300 req/s, nenhum erro 5xx, p99 de até cerca de 85 ms no primeiro pico e perto de 25 ms nos outros, e a API indo de 2 para 4 réplicas e voltando a cada rodada.](docs/img/grafana-carga-2026-12-20.png)

Cinco rodadas de 300 req/s em 20/12/2026. O painel mostra a latência medida na aplicação. No cliente, o p99 da primeira rodada foi de 2,17 s, e o das outras ficou entre 43 e 52 ms ([medição](docs/medicoes.md#cinco-rodadas-em-2012-com-a-verificação-de-imagem)).

## O que quebrou e o que aprendi

Medições feitas num notebook com Intel i5-11320H e 32 GB de RAM; o Docker Desktop recebe 8 vCPUs e 16 GB ([Consumo medido](docs/medicoes.md#consumo-medido)).

- Sem `preStop`, 989 de 11.252 requisições falharam em três `rollout restart`. Com `preStop` e keep-alive do gunicorn ajustado, 0. Veja [Rollout sob carga](docs/medicoes.md#rollout-sob-carga).
- O liveness de 2 s e 3 falhas matava pod só saturado: em uma de três rodadas a 300 req/s houve 6 restarts e 27% das respostas fora de 2xx. Com 5 s e 6 falhas, nenhuma rodada de 180 s reiniciou pod; uma rodada de 300 s, feita sem controle, teve 1 restart da sonda. Veja [HPA sob carga](docs/medicoes.md#hpa-sob-carga) e [a rodada de 300 s](docs/medicoes.md#uma-rodada-de-300-s-em-2012-sem-controle).
- O ensaio de recuperação do zero restaurou o backup num segundo cluster em 552 s e achou três problemas de ordem, hoje corrigidos e testados no CI. Veja [Ensaio de recuperação do zero](docs/backup-dr.md#ensaio-de-recuperação-do-zero).
- Depois de reiniciar o cluster, pods ficaram presos em `CreateContainerError`: em 3 ciclos, só um voltou sozinho (em 5 min 41 s) e os outros dois seguiam presos após 12 min. Veja [Problemas encontrados](docs/medicoes.md#problemas-encontrados).
- Com a API do prod escalada a zero, o alerta de SLO ficou mudo: a métrica por service do Traefik não registrava o 503. Com a métrica de router, o alerta chegou em 4 min 24 s numa segunda queda. Veja [SLOs](docs/observabilidade.md#slos).

## Como subir

Pré-requisitos: Docker, k3d, kubectl, Terraform, curl, jq e o GitHub CLI autenticado. As portas 8080, 8443 e 6550 do `127.0.0.1`, a rede `172.20.0.0/16` do Docker e cerca de 5 GiB de memória precisam estar livres. No Windows, rode no Git Bash. As versões usadas estão em [Pré-requisitos](docs/bootstrap.md#pré-requisitos).

```bash
bash scripts/bootstrap.sh
```

O script cria o cluster, aplica o Terraform, sobe dev e prod, testa backup e restore e roda o smoke em HTTPS. O passo a passo está em [Subir do zero](docs/bootstrap.md#subir-do-zero). Para destruir tudo:

```bash
k3d cluster delete homelab
rm -f infra/terraform/terraform.tfstate*
```

Se instalou a CA local (`homelab local CA`) no sistema ou no navegador, remova-a também: os comandos por sistema estão em [TLS](docs/entrega.md#tls).

## Limites conhecidos

- O prod só recebe tráfego de teste. As metas de SLO e o HPA foram conferidos contra carga sintética, até 300 req/s ([ADR 0013](docs/adr/0013-politica-de-orcamento-de-erro.md)); os requests, contra 72 h de tráfego baixo ([Capacidade](docs/capacidade.md)).
- Os três nós do k3d são containers no mesmo host e no mesmo disco. Uma falha do notebook derruba tudo ([Escopo e limites](docs/arquitetura.md#escopo-e-limites)). Em 23/12/2026 ele foi desligado e o prod ficou 20 h 36 min fora: o [postmortem](docs/postmortems/2026-12-24-boot.md) conta a volta e o que ela quebrou.
- Quando morre um nó só, o efeito depende do que ele tinha. No CI, o prod ficou de 80 a 107 s fora sem o nó do Traefik. Sem o nó do Postgres, ele só volta com o nó ou com alguém restaurando o último dump em outro ([Perda de um nó](docs/medicoes.md#perda-de-um-nó)).
- O cluster no ar roda o K3s 1.35.5, e o repositório já fixa a 1.35.12, que corrige duas falhas do Kubernetes. A troca exige recriar o cluster ([Versão do K3s](docs/bootstrap.md#versão-do-k3s)).
- O `local-path` não impõe o tamanho do PVC: o kubelet reporta cerca de 1 TB, então o `KubePersistentVolumeFillingUp` não dispara pelo crescimento do volume ([Escopo e limites](docs/arquitetura.md#escopo-e-limites)).
- Os alertas caem num receiver que grava em log. Ninguém recebe mensagem ([Roteamento de alertas](docs/observabilidade.md#roteamento-de-alertas)).
- A cópia cifrada do backup vai para uma pasta sincronizada pelo próprio notebook, e a chave do age só existe nele. Se o notebook se perder, a infraestrutura volta e as tarefas não ([Se o notebook se perder](docs/backup-dr.md#se-o-notebook-se-perder)).
- O repositório tem um mantenedor, e quem aprova o merge é o mesmo autor dos commits ([Escopo e limites](docs/arquitetura.md#escopo-e-limites)).

## Documentação

| Documento | O que tem |
| --- | --- |
| [Arquitetura](docs/arquitetura.md) | Escopo e limites, diagramas Mermaid, escolhas, estrutura do repositório e próximos passos |
| [Entrega](docs/entrega.md) | Promoção de dev para prod, Argo CD, TLS e verificação de imagem |
| [Backup e DR](docs/backup-dr.md) | Backup agendado, cópia fora do cluster, recuperação do zero e senhas do Postgres |
| [Observabilidade](docs/observabilidade.md) | Métricas, logs, SLOs com burn rate e roteamento de alertas |
| [Segurança e CI](docs/seguranca.md) | Controles de segurança e os jobs do CI |
| [Medições](docs/medicoes.md) | Consumo, rollout e HPA sob carga, diferenças em relação ao Swarm e problemas encontrados |
| [Capacidade](docs/capacidade.md) | Requests e limites contra uso de CPU e memória, por namespace e container, e o modelo de custo |
| [API](docs/api.md) | Rotas, métricas e migrations |
| [Bootstrap](docs/bootstrap.md) | Pré-requisitos com versões, o que o `bootstrap.sh` faz e o workflow `bootstrap` |
| [Cluster kubeadm](docs/kubeadm.md) | Segundo cluster em duas VMs do VirtualBox, variáveis e manutenção |
| [Runbooks](docs/runbooks/) | O que fazer em cada alerta: [backup](docs/runbooks/backup.md), [plataforma](docs/runbooks/platform.md) e [API de tarefas](docs/runbooks/tasks-api.md); e os passos para [recriar o cluster com os dados](docs/runbooks/recriar-cluster.md) e para [subir de minor e restaurar o etcd no kubeadm](docs/runbooks/kubeadm.md) |
| [Postmortem de 24/12/2026](docs/postmortems/2026-12-24-boot.md) | O notebook desligado por uma noite: linha do tempo, cinco defeitos que a volta mostrou e a correção de cada um |
| [ADRs](docs/adr/) | As 20 decisões de arquitetura e o motivo de cada uma |
| [Diagramas](docs/img/src/README.md) | Como regenerar as duas imagens deste README |

## Licença

[MIT](./LICENSE)
