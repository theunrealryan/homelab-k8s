# homelab-k8s

[![ci](https://github.com/theunrealryan/homelab-k8s/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/theunrealryan/homelab-k8s/actions/workflows/ci.yml)

Homelab pessoal de Kubernetes: a API de tarefas do [devops-api-flask](https://github.com/theunrealryan/devops-api-flask), que rodava em Docker Swarm, migrada para K3s com Kustomize, Terraform, Prometheus, Loki e Grafana.

O devops-api-flask foi o sandbox que montei durante o estágio de DevOps na Defensoria Pública do Estado do Pará (jun a nov/2025). Este repositório é a continuação pessoal dele.

## Destaques

| O quê | Resultado medido | Onde |
| --- | --- | --- |
| Rollout sem erro sob carga | Sem `preStop`, 989 de 11.252 requisições falharam em três rodadas de `rollout restart`; com `preStop` e keep-alive do gunicorn ajustado, 0 | [Rollout sob carga](#rollout-sob-carga) |
| Liveness que não mata pod saturado | A 300 req/s, com o liveness anterior, uma de três rodadas teve 6 restarts e 27% das respostas fora de 2xx; com timeout e limite de falhas maiores, nenhum restart em 13 rodadas com o HPA começando em 2 réplicas nem em 5 com 4 réplicas desde o início, e só uma rodada com erro (70 de 51.448 requisições, todos timeout ou conexão fechada, nenhum 5xx) | [HPA sob carga](#hpa-sob-carga) |
| Recuperação do cluster do zero | Um segundo cluster, criado do zero ao lado do principal, ficou com o backup restaurado e verificado em 552 s; o ensaio achou três problemas de ordem, corrigidos e testados no CI | [Ensaio de recuperação do zero](#ensaio-de-recuperação-do-zero) |
| Só imagem do CI no prod | O policy-controller nega no `tasks-prod` imagem da API sem a atestação de proveniência do CI; uma imagem sem atestação e o busybox foram negados | [Verificação de imagem](#verificação-de-imagem) |
| Backup que se prova | O job restaura o próprio dump numa instância efêmera e compara a contagem com a origem antes de manter o arquivo; uma cópia cifrada com age sai do cluster todo dia, quando o host está ligado, com o usuário logado e o Docker de pé | [Backup e restore](#backup-e-restore) |
| SLOs com burn rate | Disponibilidade e latência do prod medidas no Traefik, alertas de várias janelas testados com `promtool` e com uma queda real | [SLOs](#slos) |

## Escopo

O projeto mostra cada capacidade uma vez, na forma que ela teria num ambiente de produção, num único notebook. Isso define alguns limites:

- Os três nós do k3d são containers no mesmo host e no mesmo disco. Topology spread, PDB e réplicas mostram a configuração; uma falha do notebook derruba tudo.
- Postgres, Alertmanager, Prometheus e o Traefik (o padrão do K3s) têm uma réplica cada. O Prometheus guarda 3 dias.
- O `local-path` do K3s não impõe o tamanho do PVC: o kubelet reporta a capacidade do disco do host (cerca de 1 TB em `kubelet_volume_stats_capacity_bytes`, nos PVCs do Postgres, do Loki e do Prometheus). Os 1, 2 e 5 GiB do diagrama são só declarativos, e o `KubePersistentVolumeFillingUp` não dispara pelo crescimento do volume.
- Os alertas vão para um receiver que grava em log dentro do cluster. Ninguém recebe mensagem.
- Os Secrets do K3s são cifrados no datastore com uma chave que fica no mesmo nó. Isso protege uma cópia vazada do arquivo do datastore, não o nó.
- O repositório tem um mantenedor. Os PRs passam pelos checks obrigatórios e por commits assinados, e quem aprova o merge é o mesmo autor.

## Sumário

- [Destaques](#destaques)
- [Escopo](#escopo)
- [Arquitetura](#arquitetura)
- [Escolhas](#escolhas)
- [Estrutura](#estrutura)
- [A API](#a-api)
- [Pré-requisitos](#pré-requisitos)
- [Subir do zero](#subir-do-zero)
- [Cluster kubeadm em VMs](#cluster-kubeadm-em-vms)
- [Promover de dev para prod](#promover-de-dev-para-prod)
- [Argo CD](#argo-cd)
- [TLS](#tls)
- [Verificação de imagem](#verificação-de-imagem)
- [Backup e restore](#backup-e-restore)
- [Senhas do Postgres](#senhas-do-postgres)
- [Observabilidade](#observabilidade)
- [Segurança](#segurança)
- [CI](#ci)
- [O que mudou em relação ao Swarm](#o-que-mudou-em-relação-ao-swarm)
- [Consumo medido](#consumo-medido)
- [Rollout sob carga](#rollout-sob-carga)
- [HPA sob carga](#hpa-sob-carga)
- [Problemas encontrados](#problemas-encontrados)
- [Decisões registradas](#decisões-registradas)
- [Próximos passos](#próximos-passos)

## Arquitetura

```mermaid
flowchart LR
  U[curl / navegador] -->|127.0.0.1:8443 HTTPS<br/>8080 redireciona| LB[k3d load balancer]
  LB --> T[Traefik]

  subgraph cluster[K3s: 1 server + 2 agents]
    T -->|tasks.dev.localhost| ADEV[tasks-api]
    T -->|tasks.localhost| APROD[tasks-api x2..4]
    T -->|grafana.localhost| G[Grafana]

    subgraph dev[tasks-dev]
      ADEV -->|papel sem superuser| PDEV[(Postgres)]
    end

    subgraph prod[tasks-prod]
      APROD -->|papel sem superuser| PPROD[(Postgres)]
    end

    subgraph argocd[argocd]
      AR[Argo CD] -->|sync manual da main| APROD
    end

    subgraph monitoring[monitoring]
      P[Prometheus] -->|:9100| ADEV
      P -->|:9100| APROD
      P -->|métricas| T
      AL[Alloy] -->|logs dos pods| L[Loki]
      G --> P
      G --> L
    end
  end

  GH[GitHub Actions] -->|scan, SBOM, atestado| GHCR[(GHCR)]
  GHCR -.->|pull| APROD
```

### Diagrama de arquitetura

O fluxograma acima segue uma requisição e a imagem até o cluster. O diagrama abaixo mostra onde cada peça roda: os containers do k3d, os namespaces, os objetos de cada um, os volumes e quem cria cada parte (Terraform ou Kustomize). `tasks-dev` e `tasks-prod` saem da mesma `base`; as diferenças estão marcadas no próprio bloco.

```mermaid
flowchart TB
  user["curl / navegador<br/>*.localhost"]
  ops["Você no host<br/>kubectl apply -k · terraform apply"]

  subgraph gha["GitHub Actions (ci.yml)"]
    ci["app · manifests · terraform · e2e<br/>image: Trivy, SBOM e atestado"]
  end
  ghcr[("GHCR<br/>tasks-api:sha-SHA do commit")]

  subgraph host["Docker no host"]
    lb["Load balancer do k3d<br/>127.0.0.1:8080 → :80<br/>127.0.0.1:8443 → :443"]
    kapi["API do Kubernetes<br/>127.0.0.1:6550"]

    subgraph k3s["K3s 'homelab': server-0 + agent-0 + agent-1 · Secrets cifrados no datastore"]

      subgraph kube["kube-system (embutido no K3s)"]
        traefik["Traefik<br/>Ingress controller"]
        coredns["CoreDNS"]
        lp["local-path<br/>provisioner"]
      end

      subgraph app["tasks-dev / tasks-prod · PSS restricted · NetworkPolicy default-deny"]
        ing["Ingress tasks-api<br/>tasks.dev.localhost / tasks.localhost<br/>+ Middleware rate limit 400 req/s"]
        svcapi["Service tasks-api<br/>:80 http · :9100 metrics"]
        dep["Deployment tasks-api<br/>initContainer migrate + gunicorn :5000<br/>dev: 1 réplica · prod: HPA 2 a 4 + PDB"]
        cm["ConfigMap tasks-api<br/>PGHOST, PGUSER, PGDATABASE"]
        sec["Secret postgres<br/>password · superuser-password"]
        svcpg["Service postgres<br/>headless :5432"]
        pg["StatefulSet postgres<br/>Postgres 18 · initdb cria o papel tasks"]
        pvc[("PVC data<br/>dev 1 Gi · prod 2 Gi")]
        sm["ServiceMonitor tasks-api"]
      end

      subgraph argo["argocd (Terraform + Helm)"]
        argocd["Argo CD sem ClusterRole<br/>Application tasks-prod · sync manual"]
      end

      subgraph mon["monitoring (Terraform + Helm)"]
        prom["Prometheus<br/>kube-prometheus-stack · retenção 3 d"]
        prompvc[("PVC 5 Gi")]
        graf["Grafana<br/>grafana.localhost · dashboard Tasks API"]
        loki["Loki monolítico<br/>filesystem · retenção 72 h"]
        lokipvc[("PVC 5 Gi")]
        alloy["Grafana Alloy<br/>Deployment, 1 réplica"]
      end
    end
  end

  user --> lb --> traefik
  traefik -->|"Host: tasks.*"| ing --> svcapi --> dep
  traefik -->|"Host: grafana.localhost"| graf
  dep -->|"SQL :5432, papel tasks"| svcpg --> pg --> pvc
  dep -.->|"DNS :53"| coredns
  cm -.-> dep
  sec -.-> dep
  sec -.-> pg
  lp -.->|"provisiona"| pvc
  lp -.-> prompvc
  lp -.-> lokipvc

  sm -.->|"descoberta"| prom
  prom -->|"scrape :9100"| svcapi
  prom -->|"PodMonitor :metrics"| traefik
  prom --> prompvc
  alloy -->|"lê logs dos pods"| kapi
  alloy -->|"push"| loki --> lokipvc
  graf --> prom
  graf --> loki

  ops -->|"kubectl apply -k overlays/dev"| kapi
  ops -->|"terraform: charts, Argo CD, NetworkPolicies do monitoring,<br/>Secrets do Grafana, do Argo CD e do Postgres"| kapi
  argocd -->|"prod: sync manual de overlays/prod da main"| kapi
  ops -.->|"teste antes do PR: docker build + k3d image import"| dep
  ci -->|"push na main"| ghcr
  ghcr -.->|"dev e prod: pull por tag@digest"| dep
```

| Camada | O que roda ali | Quem cria |
| --- | --- | --- |
| Host | Containers do k3d (1 server, 2 agents, load balancer); portas 8080, 8443 e 6550 só em `127.0.0.1` | `k3d cluster create --config cluster/k3d.yaml` |
| `kube-system` | Traefik, CoreDNS e o provisionador local-path, que já vêm no K3s | K3s |
| `tasks-dev` | API, Postgres, Ingress, Middleware, NetworkPolicies, ServiceMonitor | `kubectl apply -k k8s/overlays/dev` |
| `tasks-prod` | O mesmo do dev, mais HPA e PDB | Namespace por `kubectl apply -f`; o resto pelo Argo CD, sync manual da `main` |
| `argocd` | Argo CD (controller, server, repo-server, redis), AppProjects e o Application `tasks-prod`; Roles do Argo no `tasks-prod` | Terraform (`argocd.tf`) |
| Secret `postgres` | Senhas dos papéis `tasks` e `postgres`, em campo *write-only* | Terraform (`app-secrets.tf`) |
| `monitoring` | Prometheus, Grafana, Loki, Alloy, alertas, NetworkPolicies e o dashboard | Terraform (`main.tf`) |
| `cert-manager` | cert-manager, a CA local e os ClusterIssuers | Terraform (`tls.tf`) |
| `cosign-system` | policy-controller do Sigstore e as ClusterImagePolicies | Terraform (`policy.tf`) |
| Fora do cluster | CI no GitHub Actions e a imagem no GHCR | `.github/workflows/ci.yml` |

## Escolhas

| Componente | Escolha | Por quê |
| --- | --- | --- |
| Cluster | K3s via [k3d](https://k3d.io) (K3s em containers Docker) | Sobe em cerca de um minuto e roda igual no CI. Já traz Traefik, metrics-server, local-path e controlador de NetworkPolicy |
| Ingress | Traefik embutido no K3s | Mesmo proxy da fase Swarm; as *labels* viraram objetos `Ingress` |
| Manifests | Kustomize com `base`, `overlays/dev`, `overlays/prod` e *components* de monitoramento e TLS | Sem template engine; o `kubectl` já aplica com `-k` |
| Deploy do prod | Argo CD lendo `k8s/overlays/prod` da `main`, sync manual | O sync parte da `main`, que só recebe PR com CI verde; o dev segue com `kubectl apply` antes do PR ([ADR 0008](docs/adr/0008-argo-cd-so-no-prod-com-sync-manual.md)) |
| Add-ons | Terraform com os providers `helm` e `kubernetes` | Versões de chart fixadas e `plan` antes de mudar ([ADR 0001](docs/adr/0001-terraform-para-add-ons-kustomize-para-a-app.md)) |
| Métricas | kube-prometheus-stack | Prometheus Operator descobre a API por `ServiceMonitor` |
| Logs | Loki monolítico + Grafana Alloy | O Promtail chegou ao fim de vida em mar/2026; o Alloy lê os logs pela API do Kubernetes |
| Banco | Postgres 18 em `StatefulSet` com PVC | Resolve o estado em memória da versão Swarm ([ADR 0002](docs/adr/0002-postgres-em-statefulset-sem-operador.md)) |
| Imagem | GHCR, tag pelo SHA do commit, com SBOM e proveniência assinada pelo CI | Rollback aponta para uma versão exata e verificável |
| Segredos | Senhas do Postgres e do Grafana geradas pelo Terraform como valor efêmero e gravadas em Secrets por campo *write-only*; Secrets cifrados no datastore do K3s | Nenhuma senha no Git nem no state do Terraform ([ADR 0007](docs/adr/0007-senhas-do-postgres-pelo-terraform-write-only.md)) |

## Estrutura

```
.
├─ app/                     # API Flask, testes (pytest) e Dockerfile multi-stage, usuário não root
├─ cluster/k3d.yaml         # Definição do cluster local
├─ cluster/kubeadm/         # Cluster kubeadm em duas VMs do VirtualBox: up.sh, down.sh, cloud-init e teste de NetworkPolicy
├─ docs/adr/                # Decisões de arquitetura
├─ docs/runbooks/           # O que fazer quando cada alerta chega
├─ images/postgres/         # Dockerfile da imagem do Postgres (a oficial sem o gosu nem a chave snakeoil)
├─ infra/terraform/         # kube-prometheus-stack, Loki, Alloy, Argo CD, cert-manager, policy-controller, alertas, Secrets, NetworkPolicies do monitoring e dashboard
│  ├─ charts/               # Charts locais: CA do cert-manager (homelab-ca) e políticas de imagem (image-policies)
│  ├─ values/               # Values dos charts
│  └─ dashboards/           # Dashboard do Grafana (JSON)
├─ k8s/
│  ├─ base/                 # Deployment, Service, Ingress, StatefulSet, initdb do Postgres, CronJob de backup, NetworkPolicies
│  ├─ components/monitoring # ServiceMonitor (precisa das CRDs do Prometheus Operator)
│  ├─ components/tls        # Certificate, Ingress no websecure e redirect de HTTP (precisa do cert-manager)
│  └─ overlays/{dev,prod}   # Namespace, imagem, HPA e PDB (prod)
├─ loadtest/                # Scripts do k6
├─ scripts/                 # bootstrap.sh (sobe tudo do zero), smoke.sh (CRUD pelo Traefik, usado localmente e no CI), backup.sh, restore.sh, backup-role.sh, offsite-backup.sh, post-reboot.sh, slo-gate.sh e prod-preflight.sh
├─ tests/                   # Testes das regras do Prometheus (promtool) e do health check em Lua do Argo CD
└─ .github/                 # CI e Dependabot (Renovate em renovate.json)
```

## A API

| Método | Rota | Resposta |
| --- | --- | --- |
| `GET` | `/tasks` | Lista de tarefas em ordem de id, 50 por página (`?limit=` de 1 a 100). Se houver mais, o header `Link` traz a próxima página (`</tasks?limit=50&after=50>; rel="next"`); `limit` ou `after` inválido dá 400 |
| `POST` | `/tasks` | Cria; corpo `{"title": "..."}` com 1 a 200 caracteres |
| `PUT` | `/tasks/<id>` | Atualiza `title` e/ou `done` (booleano) |
| `DELETE` | `/tasks/<id>` | Remove |
| `GET` | `/health` | *Liveness*: só confirma que o processo responde, sem tocar no banco |
| `GET` | `/ready` | *Readiness*: testa o Postgres e confere se o schema está na versão que o código espera |

As métricas Prometheus ficam em `:9100/metrics`, na porta `metrics` do mesmo Service. O Ingress só encaminha para a porta `http`, e a NetworkPolicy só deixa o Prometheus chegar na `metrics`. Corpos acima de 16 KiB recebem 413.

As rotas e o formato das respostas são os da versão Swarm; a validação de entrada ficou mais estrita (tamanho do título e `done` booleano).

O schema vem de migrations SQL numeradas em `app/tasks_api/migrations/`, aplicadas por um *initContainer* (`python -m tasks_api.migrate`) com a mesma imagem da API. Cada versão aplicada fica registrada em `schema_migrations`. O runner roda numa transação só, sob `pg_advisory_xact_lock` e com `lock_timeout` de 10 s: pods subindo juntos esperam o primeiro e não aplicam nada de novo, e uma migration que falha não deixa nada pela metade. Com o Postgres pronto, 5 de 69 inícios do init container em 7 dias receberam `Connection refused` na primeira conexão e passaram na execução seguinte, uns 2 s depois; por isso a conexão tenta de novo até 10 vezes, com 1 s de intervalo, e cada tentativa espera no máximo os 3 s do `PGCONNECT_TIMEOUT` do ConfigMap. Como o rollout mantém pods da versão anterior servindo, uma migration nova só acrescenta (coluna, tabela, índice) e nunca remove algo que a versão anterior ainda use. Por rodar dentro de uma transação, uma migration não pode usar `CREATE INDEX CONCURRENTLY` nem `VACUUM`. Migration já aplicada não se edita: a correção entra como arquivo novo.

## Pré-requisitos

| Ferramenta | Versão usada |
| --- | --- |
| Docker (Desktop ou Engine) | 29.1 |
| k3d | 5.9.0 |
| kubectl | 1.34.1 (com Kustomize 5.7.1 embutido); o K3s do `cluster/k3d.yaml` é o v1.35.5, uma minor acima, dentro da diferença que o kubectl aceita |
| Terraform | 1.17 |
| curl e jq | para o `smoke.sh` |
| GitHub CLI (`gh`) | 2.105, autenticado, para o `gh attestation verify` do `prod-preflight.sh` |
| k6 | 2.4, só para os testes de carga |

O cluster usa as portas 8080, 8443 e 6550 do `127.0.0.1` e cerca de 5 GiB de memória (ver [Consumo medido](#consumo-medido)). O Terraform baixa os charts da internet. No Windows os comandos abaixo rodam no Git Bash.

## Subir do zero

```bash
bash scripts/bootstrap.sh
```

O script faz, em ordem: cria o cluster com `cluster/k3d.yaml`, aplica os namespaces `tasks-dev` e `tasks-prod`, roda `terraform init`, `plan` e `apply`, roda o `plan` de novo com `-detailed-exitcode` para provar que o Terraform é idempotente, aplica o overlay dev (que puxa do GHCR a mesma imagem fixada no prod), cria o papel de backup, roda o smoke do dev em HTTPS, grava 3 tarefas no dev, roda um job a partir do CronJob de backup (que restaura o próprio dump e confere a contagem), tira um dump com o `backup.sh`, apaga as tarefas, restaura com o `restore.sh`, confere que a contagem voltou e roda o smoke de novo, confere com o `prod-preflight.sh` que a política de admissão aceita o Postgres da revisão e que o atestado dele passa no `gh attestation verify`, sincroniza o prod pelo Argo CD no SHA de `origin/main` (ou `SYNC_REVISION`), espera o sync terminar, cria o papel de backup do prod, roda um job de backup do prod, muda os PVs do `data-postgres-0` e do `postgres-backups` para `reclaimPolicy: Retain` (a `local-path` os cria com `Delete`), roda o `prod-preflight.sh` de novo exigindo que esses dois sejam os únicos PVs do `tasks-prod` e que ambos estejam com `Retain`, e roda o smoke do prod. O certificado da CA usado pelo smoke fica num diretório temporário.

O workflow `bootstrap` roda esse script num runner vazio do GitHub em todo PR, sob demanda e pelo cron `0 9 * * 1` (segunda-feira, 09h UTC). O cron entrou na `main` em 14/12/2026, depois das 09h UTC dessa segunda, então a primeira execução agendada é a de 21/12/2026: até 20/12/2026 (20:55 UTC), as 83 execuções do workflow vieram todas de PR. Em PR, o job `changes` só libera o job pesado `from-scratch` quando o PR muda `cluster/k3d.yaml`, `infra/terraform/`, `k8s/`, `scripts/` ou o próprio workflow; a execução agendada e a manual rodam sempre. O `from-scratch` ainda não está nas regras da `main`, então não bloqueia o merge; passa a bloquear quando entrar. Na primeira execução, o script terminou em 232 s: 31 s para o cluster, 123 s de Terraform (33 recursos), 37 s do dev e 41 s do sync e do smoke do prod.

Os namespaces da aplicação vêm antes do Terraform porque ele grava o Secret `postgres` dentro deles e cria as Roles do Argo CD no `tasks-prod`. O Terraform também instala o Argo CD com o Application `tasks-prod`, sem sync automático: o prod só sobe no primeiro sync (ver [Argo CD](#argo-cd)). O Terraform vem antes do overlay porque o overlay inclui um `ServiceMonitor`, que depende das CRDs do Prometheus Operator.

Os hosts `*.localhost` resolvem para `127.0.0.1` em navegadores e no curl. O `smoke.sh` não depende disso: com o certificado da CA ele usa `--resolve`, e sem ele manda o host no cabeçalho `Host`.

Para destruir tudo:

```bash
k3d cluster delete homelab
rm -f infra/terraform/terraform.tfstate*
certutil -user -delstore Root "homelab local CA"
```

### Ensaio de recuperação do zero

O ensaio veio antes do `bootstrap.sh`: seguiu à mão os passos do "Subir do zero" daquela época, que o script automatizou depois, num segundo cluster (`homelab-dr`, portas 9080, 9443 e 6551) ao lado do principal, a partir de um `git worktree` separado, com state do Terraform vazio e `-var kube_context=k3d-homelab-dr`. O nome, as portas e o contexto mudaram para os dois clusters rodarem juntos. O script fixa o contexto `k3d-homelab` e a porta 8443, e quem o roda sem mudança, num runner vazio, é o workflow `bootstrap`. Depois do prod no ar, os dumps mais recentes do OneDrive foram decifrados e restaurados com o `restore.sh` ([Cópia fora do cluster](#cópia-fora-do-cluster)).

A primeira tentativa travou no sync do prod, por três motivos que só aparecem num cluster vazio:

| Problema | Correção |
| --- | --- |
| O Argo CD subiu antes das CRDs do cert-manager e falhou com `unable to resolve parseableType` para o `Certificate` | `helm_release.argocd` passa a depender do cert-manager e do kube-prometheus-stack |
| O PVC `postgres-backups` (local-path, `WaitForFirstConsumer`) fica `Pending` até o primeiro job; o Argo trata PVC `Pending` como `Progressing` e não sai da wave 0 | Health check em Lua no `argocd-cm`: PVC do `local-path` em `Pending` e ainda sem nó escolhido conta como saudável; depois que o scheduler escolhe o nó, volta a ser `Progressing` até o bind |
| O HPA, na wave 0, apontava para o Deployment da wave 2 e ficou `Degraded`, o que derrubou o sync | PDB na wave 2, junto com o Deployment, e HPA na wave 3 |

Com as correções, do `k3d cluster create` ao backup do prod verificado. Além dos passos de subir o cluster, o ensaio decifrou os dumps com age e rodou o `restore.sh` em cada namespace:

| Etapa | Tempo acumulado |
| --- | --- |
| Cluster criado | 27 s |
| Terraform aplicado (28 recursos naquela versão) | 374 s |
| Dev no ar, papel `backup` criado, smoke HTTPS ok | 456 s |
| Primeiro sync do prod concluído pelo Argo | 538 s |
| Prod no ar, papel `backup`, smoke HTTPS ok | 539 s |
| Dumps do OneDrive restaurados (dev com 6 tarefas, prod com 0) | 541 s |
| Job de backup do prod com restore verificado | 552 s |

O Terraform ocupa 347 dos 552 s. O dump do prod tinha 0 tarefas, então o restore do prod conferiu o caminho e o esquema, não dados. O mesmo caminho roda no workflow `bootstrap.yml`, num runner do GitHub, com um backup e um restore no dev no lugar dos dumps do OneDrive: em todo PR que muda o que ele cobre e, a partir de 21/12/2026, toda segunda-feira. O ensaio foi manual e único; o caminho repetível é esse workflow. Com corte em 20/12/2026 às 20:55 UTC, dos 83 runs do workflow (14/12 a 20/12/2026, todos de `pull_request`), o job `from-scratch` rodou em 58: 51 passaram, 2 falharam e 5 foram canceladas. Nos 51 que passaram, ele levou de 220 s a 339 s, com mediana de 272 s, do início ao fim do job. Nos outros 25 runs o job foi pulado (24) ou o run foi cancelado antes de criar os jobs (1). Fonte: `gh api repos/theunrealryan/homelab-k8s/actions/runs/<ID>/jobs`, com `started_at` e `completed_at` do job.

| | Valor |
| --- | --- |
| Perda máxima de dados (RPO) | Meta de 24 h, quando as duas rodadas diárias acontecem: o CronJob às 21h e a cópia cifrada às 21h30, que só roda com o usuário logado e o Docker de pé. O cluster alerta quando o último dump tem mais de 26 h ([Backup agendado](#backup-agendado)). Fora do notebook, o alerta olha a idade do dump mais novo de cada namespace na pasta sincronizada e também dispara com 26 h ([Cópia fora do cluster](#cópia-fora-do-cluster)) |
| Tempo medido para reconstruir tudo com restore | 552 s no ensaio manual, com os passos acima. No workflow `bootstrap`, o job `from-scratch` levou de 220 s a 339 s (mediana de 272 s) em 51 runs de PR com sucesso, de 58 em que o job rodou (14/12 a 20/12/2026, corte às 20:55 UTC), com backup e restore no dev em vez dos dumps do OneDrive |

## Cluster kubeadm em VMs

Um segundo cluster, com o mesmo overlay dev (K3s v1.35.5 no k3d, kubeadm 1.35.12 aqui), em duas VMs do VirtualBox instaladas com kubeadm: `kcp` (control plane) e `kw1` (worker), com Calico, local-path e Traefik. Ele não substitui o k3d, que segue como o cluster do repositório. A decisão e as medições estão na [ADR 0015](docs/adr/0015-cluster-kubeadm-em-vms.md).

Pré-requisitos:

- Windows 11 com Git Bash e VirtualBox 7.1.x. Os scripts recusam rodar fora do Git Bash.
- No `PATH`: `ssh`, `ssh-keygen`, `curl`, `openssl`, `gpg`, `sha256sum`, `kubectl`, `helm`, `python`, `awk`, `sed` e `cygpath` (o Git Bash traz a maioria). O `VBoxManage` é achado em `C:\Program Files\Oracle\VirtualBox` ou pela variável `VBOXMANAGE`.
- O adaptador host-only `VirtualBox Host-Only Ethernet Adapter` com o IP 192.168.56.1.
- Cerca de 6 GiB de RAM livre (abaixo disso o worker usa 2048 MiB em vez de 2560) e cerca de 11 GB de disco, mais 578 MB do OVA em cache.
- As portas 2222, 2223 e 8000 do `127.0.0.1` livres.

```bash
bash cluster/kubeadm/up.sh
bash cluster/kubeadm/down.sh
```

O `up.sh` baixa o OVA do Ubuntu 24.04 na primeira vez, sobe as VMs, instala o cluster, aplica o overlay dev, roda o smoke contra `http://192.168.56.11:30080` e testa um caminho negado e um permitido da NetworkPolicy. No fim ele imprime o caminho do kubeconfig, que fica em `cluster/kubeadm/.work/kubeconfig` (ignorado pelo Git). Use sempre `kubectl --kubeconfig cluster/kubeadm/.work/kubeconfig ...`, para não tocar no contexto do k3d. O ciclo completo leva cerca de 8 minutos. O `down.sh` remove as VMs, mas só as que o `up.sh` criou (as VMs levam a marca `homelab/kubeadm` nos dados extras do VirtualBox).

Depois de reiniciar o host, as VMs não sobem sozinhas. `VBoxManage startvm kcp --type headless` e o mesmo para `kw1` as religam, e os nós voltam Ready sem outro passo, cerca de 45 s depois do `startvm` (medido na [ADR 0015](docs/adr/0015-cluster-kubeadm-em-vms.md#consequências)). O `prep-node.sh` desativa o cloud-init depois do provisionamento, então o reinício não procura a seed nem muda as chaves de host SSH. Se uma VM travar no boot (acontece com o VirtualBox sobre a WHP), desligue-a com `VBoxManage controlvm <vm> poweroff` e inicie de novo. Se o cluster não voltar, rode `down.sh` e `up.sh`.

Variáveis de ambiente:

| Variável | Padrão | Quando trocar |
| --- | --- | --- |
| `KUBEADM_CACHE` | `~/.cache/homelab-kubeadm` | Guardar o OVA em outro disco |
| `K8S_VERSION` | `1.35.12` | Subir outra versão do Kubernetes (`x.y.z`) |
| `CONTAINERD_VERSION` | `2.2.1-0ubuntu1~24.04.4` | O Ubuntu trocou o pacote em `noble-updates` e o pin deixou de existir |
| `OVA_BASE` | `https://cloud-images.ubuntu.com/noble/20261215` | A pasta datada saiu do servidor do Ubuntu |
| `OVA_SHA256` | SHA-256 do OVA dessa pasta | Sempre junto com `OVA_BASE` |
| `K8S_KEY_FINGERPRINT` | `DE15B14486CD377B9E876E1A234654DA9A296436` | O `pkgs.k8s.io` trocou a chave de assinatura da minor (40 dígitos hexadecimais maiúsculos) |
| `VM_CPUS` | `1` | Repetir o teste com 2 vCPU (ver ADR) |
| `HOSTONLY_ADAPTER` | `VirtualBox Host-Only Ethernet Adapter` | O adaptador tem outro nome (precisa estar em 192.168.56.1) |
| `CP_MEMORY_MIB` | `2560` | Mais ou menos memória no control plane |
| `WORKER_MEMORY_MIB` | 2560, ou 2048 com menos de 6 GiB livres | Forçar um valor |
| `VBOXMANAGE` | achado no `PATH` ou em `C:\Program Files\Oracle\VirtualBox` | Instalação em outro lugar |
| `NETPOL_PROBE_IMAGE` | `busybox:1.37@sha256:...` | Outra imagem de teste (precisa de digest) |

Três coisas envelhecem sozinhas: a pasta datada do OVA (o Ubuntu mantém poucas), o pin do containerd (o Ubuntu substitui o pacote) e a chave do `pkgs.k8s.io`, que expira em 29/12/2026. O `up.sh` falha nesses casos, e as variáveis acima trocam os valores. Antes de criar qualquer VM, ele baixa a `Release.key` no host (precisa do `gpg`, que o Git Bash traz) e aborta com a causa se o fingerprint diferir de `K8S_KEY_FINGERPRINT` ou se a chave expirou. Os certificados do cluster valem 1 ano; `kubeadm certs check-expiration` no `kcp` mostra as datas. Para renová-los, recrie o cluster com `down.sh` e `up.sh` ou rode `kubeadm certs renew all` no `kcp`; neste caso reinicie também os static pods do control plane (como root, mova os manifestos de `/etc/kubernetes/manifests` para fora, espere cerca de 30 s e devolva-os) e copie de novo o `/etc/kubernetes/admin.conf` para `cluster/kubeadm/.work/kubeconfig`. Os pins do `up.sh` (Kubernetes, containerd, Calico, local-path, busybox, Traefik) não passam pelo Renovate e mudam à mão. O job `manifests` do CI confere que o `up.sh` e o `ci.yml` fixam a mesma CRD do ServiceMonitor e que o `up.sh` e o `netpol-check.sh` usam o mesmo digest do busybox.

## Promover de dev para prod

Os dois ambientes vivem no mesmo cluster, em namespaces separados ([ADR 0003](docs/adr/0003-dev-e-prod-no-mesmo-cluster.md)). O `tasks-dev` tem `LimitRange` e `ResourceQuota` (4 CPUs e 3 GiB de limites somados), para um teste de carga no dev não passar de 4 dos 8 vCPUs do notebook. O `LimitRange` põe limite de 1 CPU em todo container do dev que não declara o seu, e o prod não tem limite de CPU ([ADR 0004](docs/adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)): um teste de carga no dev não reproduz o comportamento de CPU do prod. A mudança passa pelo `dev` primeiro, e a `main` só aceita PR com os checks `app`, `manifests`, `terraform` e `e2e` passando:

1. Testar a mudança no `tasks-dev` com um build local, antes do PR. O `homelab-ca.crt` dos comandos vem do cluster: extraia-o com o `kubectl get secret homelab-ca` de [TLS](#tls) se ainda não existir. O `kubectl set image` troca a imagem só até o próximo `kubectl apply -k`, que volta o dev ao que está no Git:

   ```bash
   docker build -t tasks-api:dev app && k3d image import tasks-api:dev -c homelab
   kubectl -n tasks-dev set image deployment/tasks-api migrate=tasks-api:dev api=tasks-api:dev --context k3d-homelab
   bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost homelab-ca.crt
   kubectl apply -k k8s/overlays/dev --context k3d-homelab
   ```

2. Abrir PR. O CI roda testes com Postgres real, valida os manifests, sobe um K3s descartável com o build do commit, faz o smoke test e um teste de carga curto.
3. Depois do merge, o CI escaneia e publica a imagem `ghcr.io/<OWNER>/homelab-k8s/tasks-api:sha-<SHA>`. Esse build é outro, e o digest publicado ainda não rodou em lugar nenhum.
4. Conferir a origem da imagem com o `gh attestation verify` de [Verificação de imagem](#verificação-de-imagem) (repositório, workflow `ci.yml` e `refs/heads/main`, os mesmos que a política de admissão exige) e, em outro PR, atualizar `newTag` e `digest` nos overlays `dev` e `prod`. O digest vem de `docker buildx imagetools inspect <imagem>:sha-<SHA>`, com o SHA do commit de código que o CI publicou. O Kustomize gera `tag@digest`, e o kubelet usa o digest, então um novo push na mesma tag não muda o que roda. O check `manifests` falha se os dois overlays fixarem imagens diferentes, e o workflow `bootstrap` sobe o cluster do zero com os overlays do PR. Antes do merge, aplicar o overlay dev da branch e rodar o smoke do dev: é ali que o digest publicado roda pela primeira vez.
5. Depois do merge, rodar `bash scripts/slo-gate.sh`, que confere os alertas de SLO disparados no prod pela [ADR 0013](docs/adr/0013-politica-de-orcamento-de-erro.md). Com queima rápida de orçamento (`critical`), o script lista o alerta e sai com 1. A exceção da ADR é a própria correção: com `SLO_GATE_REASON="<motivo>"`, o script lista o alerta e sai com 0, e o motivo vai no PR. Se a consulta ao Prometheus falhar, também sai com 1, e a promoção espera. Queima lenta (`warning`) aparece na saída sem erro: a promoção segue se a causa for conhecida, estiver registrada no PR e não estiver no que vai ser promovido. Em seguida, rodar `git fetch origin` e `bash scripts/prod-preflight.sh <SHA do merge da promoção>`: o script lê os manifestos com `git show` no repositório local, e a revisão é o commit do merge do PR de promoção (o mesmo que vai em `revision` no sync), não o SHA da imagem do passo 3. Ele sai com 1 se o StatefulSet e o CronJob de backup dessa revisão não têm exatamente uma referência de imagem do Postgres (do GHCR ou a oficial), se a política de admissão do cluster não cobre o repositório dela, se a `postgres-provenance` não está com `mode: enforce`, se o namespace `tasks-prod` está sem o label `policy.sigstore.dev/include=true`, se o `gh attestation verify` não acha o atestado de proveniência do digest (repositório, workflow `ci.yml` e `refs/heads/main`), ou se algum PV do `tasks-prod` está com `reclaimPolicy: Delete`. Apagar o PVC de um PV com `Delete` apaga os dados, e o `bootstrap.sh` deixa os dois PVs do prod com `Retain`. Para religar um PV `Released`, veja o [runbook de backup](docs/runbooks/backup.md#pvc-do-prod-apagado). Depois, sincronizar o Application `tasks-prod` no Argo CD (pela UI ou pelo comando em [Argo CD](#argo-cd)) e rodar o smoke:

```bash
kubectl -n tasks-prod rollout status deployment/tasks-api --context k3d-homelab
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.localhost homelab-ca.crt
```

O prod tem HPA de 2 a 4 réplicas por CPU ([ADR 0004](docs/adr/0004-hpa-por-cpu-sem-limite-de-cpu.md)), `PodDisruptionBudget` e mais memória. Para voltar uma versão, sincronizar o Application na revisão anterior da `main` (o mesmo comando, com o SHA anterior em `revision`) e, em seguida, abrir o PR que reverte a promoção. Até o merge desse PR, o Application aparece `OutOfSync`, o `ArgoAppOutOfSync` dispara depois de 1 h, e um sync da `main` traria a versão com defeito de volta. No ensaio de 15/12/2026 (UTC), a volta de `sha-ac762aa` para `sha-e150d38` levou 88 s até o rollout terminar, e o avanço de novo, 70 s; uma sonda em `GET /tasks`, com 0,2 s de pausa entre as requisições, teve 466 respostas 200 e nenhuma falha nas duas trocas. Um `kubectl rollout undo` seria desfeito no próximo sync.

## Argo CD

O Argo CD gerencia só o `tasks-prod` ([ADR 0008](docs/adr/0008-argo-cd-so-no-prod-com-sync-manual.md)). O Application lê `k8s/overlays/prod` da `main` e nunca sincroniza sozinho: sem `automated` e sem finalizer de cascata. O prune não fica na política do Application; ele vai em cada sync manual (`"prune":true` no comando abaixo), depois de o dry-run mostrar o que sairia. O StatefulSet e o PVC dos backups levam `Prune=false,Delete=false`. O Argo roda sem ClusterRole: enxerga só o `tasks-prod`, e só os tipos listados em `argocd_managed_resources` no `argocd.tf` (sem Secrets, ServiceAccounts nem RBAC), sem recursos de cluster, por isso o Namespace fica fora do app e é criado com `kubectl apply -f`. O controller escreve só nos tipos que o overlay aplica; nos filhos que ele só observa (pods, ReplicaSets, ControllerRevisions, Endpoints, EndpointSlices, Jobs e CertificateRequests, em `argocd_observed_resources`), tem só `get`, `list` e `watch`. O `argocd-server`, que atende a interface e a API, tem `get` e `patch` nos tipos que o app usa e `delete` em todos eles menos PVC. O controller também não apaga PVC (`argocd_undeletable_resources`), e um Delete num PVC pela interface passa pela conta do `argocd-server`, que não tem o verbo: `kubectl auth can-i delete persistentvolumeclaims -n tasks-prod --as=system:serviceaccount:argocd:argocd-application-controller --context k3d-homelab` responde `no`, e com `--as=system:serviceaccount:argocd:argocd-server` também; `patch` responde `yes` nas duas (conferido em 20/12/2026). Sem `--as`, o comando usa a identidade do kubeconfig, que é admin, e responde `yes`. Isso segura o clique errado, não alguém decidido: com `patch` e `delete` no StatefulSet, ou com `patch` nos `ownerReferences` de um PVC, ainda dá para levar o Kubernetes a apagar o volume. Todo PVC do overlay precisa de `Prune=false`; sem a anotação, o prune de um PVC tirado do Git tentaria um delete que o RBAC nega, e o sync falharia. O PVC de dados do Postgres vem do `volumeClaimTemplates` do StatefulSet e o Argo não o rastreia. As opções de sync `Replace=true` e `Force=true` apagam antes de recriar e falhariam em PVC; nenhuma está em uso. Depois da mudança, o sync com prune que promoveu a imagem `sha-ac762aa` terminou `Succeeded`. `kubectl auth can-i get secrets --as=system:serviceaccount:argocd:argocd-server -n tasks-prod` responde `no`, e manifesto, logs e árvore do app continuam respondendo 200 pela API. O AppProject `tasks-prod` aceita só este repositório e só esse namespace, e bloqueia `Role` e `RoleBinding`; o projeto `default` não permite nada.

A UI não tem Ingress. Para abrir, faça um port-forward e entre como `admin` em https://localhost:8081 (certificado autoassinado):

```bash
kubectl port-forward svc/argocd-server -n argocd 8081:443 --context k3d-homelab
terraform -chdir=infra/terraform output -raw argocd_admin_password_command
```

O sync manual também sai pelo `kubectl`, sem a CLI do Argo. Primeiro em dry-run, depois de verdade:

```bash
git fetch origin && sha=$(git rev-parse origin/main)
kubectl patch application tasks-prod -n argocd --context k3d-homelab --type merge \
  -p '{"operation":{"initiatedBy":{"username":"admin"},"sync":{"revision":"'"$sha"'","dryRun":true,"prune":true,"syncOptions":["ServerSideApply=true"]}}}'
kubectl get application tasks-prod -n argocd --context k3d-homelab \
  -o jsonpath='{.status.operationState.phase} {.status.operationState.message}{"\n"}'
```

Antes do sync, `kubectl diff -k k8s/overlays/prod --context k3d-homelab` mostra o que vai mudar. Se o prod passar a usar um tipo de CRD instalado depois que o controller subiu, reinicie o `argocd-application-controller` antes: o *server-side diff* não conhece o schema e a sync falha com `unable to resolve parseableType`. Para o sync real, o mesmo `patch` sem `"dryRun":true`, com o mesmo SHA. O sync vai pelo SHA do merge, não por `main`, para que o dry-run, o sync real e o registro em `status.operationState.syncResult.revision` apontem para o mesmo commit mesmo que outro PR entre no meio.

O Prometheus coleta as métricas do controller do Argo. `ArgoAppOutOfSync` avisa quando o Application fica diferente da `main` por mais de 1 h, seja por falta do sync manual depois de um merge, seja por alguém ter mudado o cluster à mão; `ArgoAppUnhealthy` avisa saúde fora de `Healthy` e `Progressing` por 10 min; `ArgoMetricsAbsent` avisa quando as métricas somem. O AppProject tem `orphanedResources.warn`: um recurso criado à mão no `tasks-prod`, sem a marca de rastreio do Argo, aparece como condição no Application. Só entram os tipos que o controller enxerga, então Secrets e ServiceAccounts ficam de fora. Um recurso que o Argo criou e que saiu do Git é outro caso: continua rastreado e deixa o Application `OutOfSync` por precisar de prune. Foi o que aconteceu depois da promoção de 14/12/2026: o ConfigMap gerado `postgres-backup-299k7k6mcc`, da versão anterior do script de backup, ficou no cluster, e o `argocd_app_info` passou a mostrar `sync_status="OutOfSync"` com saúde `Healthy`, o caso que o `ArgoAppOutOfSync` cobre. Desde então, o sync documentado leva `prune: true`. Em 14/12/2026, o dry-run com prune listou como `pruned (dry run)` exatamente os três ConfigMaps gerados que tinham sobrado (`postgres-backup-299k7k6mcc`, `postgres-backup-5cdd8t9f2g` e `postgres-initdb-c5tkff45m9`), entre 24 recursos; o sync real apagou os três, o Application voltou a `Synced`, e o StatefulSet, o CronJob e os dois PVCs continuaram no lugar. O prod não recebe mais `kubectl apply`: o Argo aplica com *server-side apply* e a anotação `last-applied-configuration` do `kubectl` fica desatualizada. A senha do `admin` segue o padrão do Grafana: gerada no apply, fora do state, trocada subindo o default de `argocd_admin_password_revision` em `variables.tf`. Com `-var`, o `plan` seguinte sem o `-var` volta à revisão anterior e troca a senha de novo.

## TLS

O cert-manager (v1.21.3, instalado pelo Terraform em `tls.tf`) emite os certificados do Ingress a partir de uma CA local ([ADR 0009](docs/adr/0009-tls-com-ca-local-na-porta-8443.md)). A CA raiz é autoassinada, vale 10 anos e mantém a mesma chave na renovação (`rotationPolicy: Never`). Ela tem *name constraints* críticas: só vale para `localhost` e seus subdomínios, `127.0.0.0/8` e `::1`. Cada ambiente tem um Certificate de 90 dias para o próprio host, renovado 30 dias antes do fim.

A API responde em HTTPS em `127.0.0.1:8443`. Em HTTP, na `8080`, um `IngressRoute` com o Middleware `redirectScheme` devolve 302 para `https://<host>:8443`, com o mesmo caminho e a mesma query, sem HSTS. O Grafana continua em HTTP. O TLS mora no component `k8s/components/tls`; no dev, o component `k8s/overlays/dev/tls` troca o host, e o e2e do CI tira essa linha do overlay para continuar em HTTP sem cert-manager.

Do cluster sai só o certificado da CA, nunca a chave. Para o curl, passe o arquivo ao `smoke.sh`. Para o Edge e o Chrome, instale no repositório do usuário no Windows:

```bash
kubectl get secret homelab-ca -n cert-manager --context k3d-homelab -o jsonpath='{.data.ca\.crt}' | base64 -d > homelab-ca.crt
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost homelab-ca.crt
certutil -user -addstore Root homelab-ca.crt
```

O Firefox usa o próprio repositório de certificados e não lê o do Windows. O curl do Git Bash usa Schannel, que exige checagem de revogação e recusa uma CA sem CRL com `CERT_TRUST_REVOCATION_STATUS_UNKNOWN`. Por isso o `smoke.sh` passa `--ssl-revoke-best-effort`, que não tem efeito nos outros backends.

Medido no dev:

- Com a CA, o handshake passa e o smoke também; sem ela, o curl recusa a conexão.
- A mesma CA emitiu um certificado para `nc-test.example.com`. O cert-manager não confere a constraint, mas o `openssl verify` recusou com `permitted subtree violation`. O de `tasks.dev.localhost` validou.
- Renovação forçada pela condição `Issuing` no status (é o que o `cmctl renew` faz): a revisão foi de 1 para 2, e em menos de 15 s o Traefik já servia o serial novo, com o smoke passando.
- O alerta `CertificateExpiringSoon` (menos de 20 dias de validade) entrou em `pending` com o certificado de teste de 24 h. O ServiceMonitor do cert-manager usa `honorLabels`; sem isso, o label `namespace` da métrica vinha como `cert-manager` em vez do namespace do certificado.
- Abrir a porta com `k3d node edit --port-add` recria o load balancer: 15 de 169 requisições ao prod ficaram sem resposta, por cerca de 7 s.

## Verificação de imagem

No `tasks-prod`, só sobe pod com imagem que o CI deste repositório construiu e atestou ([ADR 0010](docs/adr/0010-verificacao-de-imagem-no-prod.md)). O policy-controller do Sigstore (chart 0.10.8 com a imagem v0.15.1 fixada por tag e digest em `infra/terraform/values/policy-controller.yaml`; o `renovate.json` cobre essa linha, mas o app do Renovate não está instalado e ela muda à mão) vale só para namespaces com o label `policy.sigstore.dev/include: "true"`, e o `namespace.yaml` do prod é o único que tem. O job `manifests` do CI falha se o label sumir.

| Imagem | Política |
| --- | --- |
| `ghcr.io/<OWNER>/homelab-k8s/tasks-api` | Atestado SLSA de proveniência em formato *bundle*, com certificado do Fulcio emitido para `.github/workflows/ci.yml@refs/heads/main` deste repositório e entrada no Rekor |
| `ghcr.io/<OWNER>/homelab-k8s/postgres` | Mesma regra da API, na `ClusterImagePolicy` `postgres-provenance` ([ADR 0016](docs/adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)). A política não guarda digest: um bump do Postgres não exige `terraform apply`. Na primeira troca, a política vem antes do sync do Argo, porque o StatefulSet apaga o `postgres-0` antes de criar o novo e o pod novo seria barrado; o `prod-preflight.sh` recusa o sync se a política do cluster não cobre o repositório da imagem pedida |
| Qualquer outra | Negada (`no-match-policy: deny`) |

O `actions/attest` publica o bundle no GHCR com `push-to-registry: true`. O GHCR não tem a API de *referrers* do OCI 1.1, então o bundle fica na tag `sha256-<digest>`, e o policy-controller o encontra pelo caminho do cosign, com `enable-oci11` desligado. Ligada, essa flag faz a v0.15.1 aceitar como atestado um *referrer* `in-toto` sem verificar a assinatura; num registry local, uma imagem com um DSSE de assinatura inválida passou com a flag ligada e foi negada com ela desligada ([ADR 0010](docs/adr/0010-verificacao-de-imagem-no-prod.md)).

Medido com pods em `--dry-run=server`, que passam pela admissão sem criar nada:

- A imagem que roda no prod foi admitida. Trocando a identidade exigida para `@refs/heads/nope`, a mesma imagem foi negada com `no matching CertificateIdentity found`.
- `sha-9484d6d`, uma imagem antiga do próprio CI sem bundle no registry, foi negada com `no valid bundles exist in registry`. `busybox` foi negada por não ter política.
- O webhook também cobre `pods/ephemeralcontainers`, o subrecurso que o `kubectl debug` usa. Num pod da API do prod, um container efêmero com busybox foi barrado primeiro pelo Pod Security `restricted`; com o securityContext que o `restricted` exige, o webhook negou `busybox:1.36` por não ser digest e, com o digest, por não ter política.
- Um `rollout restart` da API no prod com a política ligada: 231 requisições pela sonda, nenhuma falha.
- O webhook roda com 2 réplicas, que somavam 204 MiB em 20/12/2026 ([Consumo medido](#consumo-medido)). O PDB do chart exige 1 disponível, e com uma réplica só o drain do nó dela travaria.
- A CRD do chart (0.10.8, app 0.13.1) e a da v0.15.1 têm os mesmos 94 campos em `v1alpha1` e `v1beta1`, então rodar a imagem nova sobre ela não descarta nenhum campo das políticas.

### Quebra de vidro

O webhook tem `failurePolicy: Fail`. Sem ele, nenhum pod novo sobe no prod. Os pods que já rodam continuam, mas HPA, troca de nó e rollout ficam travados.

| Situação | O que acontece | Medido |
| --- | --- | --- |
| Webhook fora (0 réplicas) | Criação de pod no prod falha com `no endpoints available for service "webhook"` | sim |
| Rollback para imagem sem bundle no registry | Negado, como no teste com `sha-9484d6d` | sim |
| Verificação acima do timeout | Com o SBOM assinado também no GHCR, o webhook levou 6,5 s por imagem, contra 3,4 s só com a proveniência. O Deployment tem duas referências à imagem (`api` e o init container `migrate`) e passou dos 10 s padrão: `failed calling webhook "policy.sigstore.dev" ... context deadline exceeded`. O mesmo erro já tinha aparecido no runner do workflow do zero. O timeout dos dois webhooks foi para 25 s (`cosign.webhookTimeoutSeconds`) e o atestado do SBOM fica só no armazenamento de atestados do GitHub | sim, com dry-run da promoção antes e depois |
| Sem internet | O webhook sobe, mas a verificação falha com `Get "https://ghcr.io/v2/": ... connection refused`, inclusive para a imagem que já roda. Conexões abertas antes da queda seguem funcionando até fecharem | sim, com NetworkPolicy de saída no `cosign-system` e restart do webhook |

Se o release do policy-controller for recriado, as políticas somem junto com as CRDs; rode `terraform -chdir=infra/terraform apply -replace=helm_release.image_policies`. Para liberar o prod, tire o label do namespace. Depois do incidente, devolva o label com `kubectl apply -f`:

```bash
kubectl label namespace tasks-prod policy.sigstore.dev/include- --context k3d-homelab
kubectl apply -f k8s/overlays/prod/namespace.yaml --context k3d-homelab
```

Sem o label, um pod de teste no prod passou pelo webhook e foi barrado só pelo Pod Security, que continua valendo. Se o label não voltar, o `NamespaceAdmissionLabelMissing` dispara depois de 30 min ([runbook](docs/runbooks/platform.md#namespaceadmissionlabelmissing)).

## Backup e restore

`backup.sh` gera um `pg_dump` em formato custom dentro de `backups/`, que fica fora do Git. `restore.sh` escala a API do namespace a zero, espera os pods saírem, aplica o dump com `pg_restore --clean --if-exists --single-transaction`, mostra quantas tarefas ficaram e devolve a API ao número de réplicas que tinha. Os `DROP` e os `CREATE` vão numa transação só: se o restore falha no meio, o Postgres desfaz tudo, o banco fica como estava e a API volta sobre os dados antigos. Para conferir, um event trigger num banco de teste do dev rejeitou o `CREATE TABLE` depois dos `DROP`: com `--exit-on-error` sozinho o banco ficou sem nenhuma tabela, com `--single-transaction` as 6 tarefas continuaram lá. Fora do `tasks-dev`, pede que o nome do namespace seja digitado antes de começar (ou `CONFIRM=<namespace>` no ambiente). Antes de parar a API, confere o arquivo com `pg_restore --list`: um arquivo que não é dump encerra o script com a API no ar. Se algum pod da API continua de pé 90 s depois da escala a zero, ou se o `kubectl` falha ao conferir, o script para antes do `pg_restore` e devolve as réplicas. Com essa espera reduzida para 1 s numa cópia do script, ele parou em 5 s, com a API de volta e o banco com as mesmas 6 tarefas. No `tasks-dev`, com um dump do `backup.sh`, o script levou 18 s do começo ao fim, voltou com as 6 tarefas, e o smoke passou em seguida:

```bash
bash scripts/backup.sh tasks-prod
bash scripts/restore.sh tasks-prod backups/tasks-prod-<DATA>.dump
```

No `tasks-prod`, o restore deixa a API sem réplica enquanto roda. Nesse intervalo o Traefik responde 503 (`no available server`), que conta contra o SLO de disponibilidade ([SLOs](#slos)), e com mais de 2 min sem réplica o `TasksApiNoReplicasAvailable` dispara, como `critical` no prod ([Roteamento de alertas](#roteamento-de-alertas) mede esse caminho no dev). O 503 vem do `allowEmptyServices=true` com que o K3s instala o Traefik; sem essa opção, o Traefik não cria a rota para um Service sem endpoint, e a queda some das métricas do router.

O dump preserva o dono das tabelas, então o papel `tasks` precisa existir no destino. Num volume novo, o initdb do Postgres cria esse papel antes do restore.

Teste no `tasks-dev`: 3 tarefas criadas, dump de 2,5 KB, as 3 apagadas pela API, restore. As 3 voltaram com os mesmos ids, a tabela continuou com dono `tasks` e a tarefa criada em seguida recebeu o id 5, o que mostra que a sequência também foi restaurada.

### Backup agendado

O CronJob `postgres-backup` roda todo dia às 21h (`America/Belem`) nos dois ambientes ([ADR 0011](docs/adr/0011-backup-agendado-com-restore-verificado.md)). Ele grava o dump como `.partial` no PVC `postgres-backups`, restaura esse arquivo numa instância efêmera do Postgres dentro do próprio pod e conta as linhas de `tasks`. A contagem é comparada com a da origem no mesmo snapshot: uma sessão do `psql` abre uma transação `REPEATABLE READ`, exporta o snapshot com `pg_export_snapshot()` e conta as linhas, e o `pg_dump --snapshot` lê exatamente esse estado. Se o restore tem outro número, o job falha, mesmo com escritas durante o dump. No dev, com 300 mil linhas e 400 inserts rodando durante o job, o snapshot tinha 300.043 linhas e o restore também; os inserts que chegaram depois do snapshot ficaram para o próximo dump. Só depois do restore o arquivo ganha o nome final. Se o restore falhar, o job falha e o `.partial` é apagado. Ficam os 7 dumps mais recentes.

O job conecta com o papel `backup`, que só tem `pg_read_all_data`. A senha fica no Secret `postgres-backup`, gerado pelo Terraform por campo *write-only*, separado do Secret `postgres` para que trocar uma senha não mexa nas outras. O papel não vem do initdb, porque o initdb só roda num volume vazio. Ele é criado por um script idempotente, que lê a senha do Secret por stdin e roda `psql` dentro do `postgres-0`. Num ambiente novo, a ordem é `terraform apply` (cria o Secret), apply do overlay ou sync do Argo, esperar o `postgres-0` ficar pronto, `backup-role.sh` e um job manual:

```bash
bash scripts/backup-role.sh tasks-dev
kubectl create job backup-manual -n tasks-dev --from=cronjob/postgres-backup --context k3d-homelab
kubectl logs job/backup-manual -n tasks-dev --context k3d-homelab
```

Alertas: último sucesso há mais de 26 h, CronJob há 26 h sem nenhum sucesso, e job do CronJob falhado nas últimas 26 h. O CronJob não roda com o notebook desligado. Se o cluster voltar até 1 h depois das 21h, o `startingDeadlineSeconds` ainda dispara a rodada; depois disso ela é descartada e o alerta de 26 h avisa. Um job criado com `--from=cronjob` pertence ao CronJob e, quando termina, atualiza o `lastSuccessfulTime` dele: no dev, um job manual que terminou às 15:52:14 mudou o campo para 15:52:14. Então uma rodada manual com sucesso limpa os dois alertas de 26 h. O alerta de job falhado vale para qualquer job do CronJob, agendado ou manual, e some quando um job iniciado depois termina com sucesso.

O PVC `postgres-backups` usa o local-path, que só cria o volume quando um pod o monta (`WaitForFirstConsumer`). Até o primeiro job, ele fica `Pending`. A saúde padrão do Argo CD trata isso como `Progressing` e prendia o sync; um health check em Lua no `argocd-cm` conta como saudável o PVC do `local-path` em `Pending` que ainda não tem nó escolhido ([Ensaio de recuperação do zero](#ensaio-de-recuperação-do-zero)). O `tests/argocd-health/run.sh` cobre os quatro casos (Bound, Lost, Pending antes e depois da escolha do nó) com a mesma imagem do Argo CD do cluster.

Os dumps ficam no disco do nó do k3d que hospeda o volume. Para restaurar um deles, copie com `docker cp` e use o `restore.sh` (no Git Bash, `MSYS_NO_PATHCONV=1` evita que o caminho do container vire caminho do Windows):

```bash
ns=tasks-dev
pv=$(kubectl get pvc postgres-backups -n $ns --context k3d-homelab -o jsonpath='{.spec.volumeName}')
node=$(kubectl get pv $pv --context k3d-homelab -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')
dir=$(kubectl get pv $pv --context k3d-homelab -o jsonpath='{.spec.local.path}')
f=$(MSYS_NO_PATHCONV=1 docker exec $node sh -c "ls -1r $dir/tasks-*.dump | head -1")
mkdir -p backups && MSYS_NO_PATHCONV=1 docker cp "$node:$f" backups/
bash scripts/restore.sh $ns "backups/$(basename $f)"
```

No `tasks-dev`, o dump mais recente do PVC, copiado assim, voltou com as 6 tarefas, e o smoke passou em seguida.

Medido:

- No dev, os dois primeiros jobs falharam com `Connection refused`. A NetworkPolicy libera o pod do backup, mas o kube-router ainda não tinha o IP do pod novo quando a primeira conexão saiu. O script agora tenta o `pg_isready` até 30 vezes, com 1 s entre as tentativas; no job seguinte, bastou 1 nova tentativa.
- Com o papel `backup`, `SELECT` funciona, `INSERT` dá `permission denied for table tasks` e `CREATE TABLE` dá `permission denied for schema public`.
- Num Postgres 18 com 500 mil linhas (63 MB), o script gerou um dump de 14,6 MB e verificou o restore em 4 s, nas duas rodadas.

### Cópia fora do cluster

O PVC fica no disco do notebook, junto com o banco. `scripts/offsite-backup.sh` roda no host, fora do cluster ([ADR 0012](docs/adr/0012-copia-do-backup-fora-do-cluster-com-age.md)). Ele copia por `docker cp` os dumps que ainda não estão no destino, cifra cada um com [age](https://age-encryption.org) para uma chave pública e grava em `OFFSITE_DIR`. O `terraform.tfstate` vai junto, também cifrado, só quando o hash muda. Ficam os 14 mais recentes de cada tipo. Nenhuma credencial entra no cluster: o destino é uma pasta local que o cliente do OneDrive sincroniza.

```bash
mkdir -p ~/.config/homelab-k8s
age-keygen -o ~/.config/homelab-k8s/age-identity.txt
age-keygen -y ~/.config/homelab-k8s/age-identity.txt > ~/.config/homelab-k8s/age-recipient.txt
mkdir -p ~/OneDrive/homelab-backups
OFFSITE_DIR=~/OneDrive/homelab-backups bash scripts/offsite-backup.sh
```

A chave privada fica fora do repositório e da pasta sincronizada. No Windows, a ACL dela fica só com o usuário atual:

```bash
powershell.exe -NoProfile -Command '$f = Join-Path $env:USERPROFILE ".config\homelab-k8s\age-identity.txt"; $who = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name; icacls $f /inheritance:r /grant:r "${who}:F"'
```

Sem uma cópia da chave fora do notebook, os arquivos do OneDrive não servem para nada se o notebook se perder. Na pasta sincronizada, só o log, o `last-success` e o sha256 do state ficam em texto claro.

Uma falha num namespace (PVC ausente, container do nó parado) ou no state não impede o resto: o script registra `falha em <ns>` ou `falha no state do Terraform` no log, termina com código 1 e não atualiza o `last-success`. Arquivos `.partial` de uma rodada interrompida são apagados na seguinte. O script recusa um `OFFSITE_DIR` que não existe, para não gravar numa pasta fora da sincronização quando o OneDrive muda de lugar, e um `KEEP` que não seja inteiro maior que zero.

Ao fim de uma rodada sem falhas, o script grava duas séries em `/var/lib/node-exporter/textfile/offsite_backup.prom`, dentro do container do nó (`METRICS_NODE`, padrão `k3d-homelab-server-0`): o horário da rodada e, por namespace, o horário do dump mais novo que está no destino, lido do nome do arquivo. A escrita vai para um arquivo temporário e termina num `mv`, para o coletor nunca ler um arquivo pela metade. O node-exporter lê o diretório pelo coletor textfile, montado por `hostPath` só de leitura. O `OffsiteBackupTooOld` dispara quando o dump mais novo de um namespace no destino passa de 26 h; assim pega a tarefa que não rodou e também a que roda sem dump novo para copiar. O `OffsiteBackupMetricAbsent` dispara quando a série some por 1 h ([runbook](docs/runbooks/backup.md#offsitebackuptooold)). As duas regras olham a pasta local, e o envio dela para a nuvem fica com o cliente do OneDrive. O arquivo vive no container do nó e some quando o cluster é recriado; rodar a tarefa à mão logo depois evita o segundo alerta. Se a cópia terminar e só a escrita da métrica falhar, o script registra isso no log, deixa o `last-success` no horário antigo e termina com código 1.

No Windows, uma tarefa agendada roda o script todo dia às 21h30, meia hora depois do CronJob, e só com o usuário logado e o Docker de pé. Em 20/12/2026, `Get-ScheduledTask` mostrou `DisallowStartIfOnBatteries` e `StopIfGoingOnBatteries` ligados e `StartWhenAvailable` desligado: com o notebook na bateria a tarefa não inicia, se ele passar para a bateria durante a execução ela é interrompida, e uma rodada perdida (notebook desligado ou em suspensão às 21h30) não é recuperada depois. A tarefa chama um wrapper local que exporta `OFFSITE_DIR` e o caminho do `age` e manda a saída para `task-output.log`:

```bash
MSYS_NO_PATHCONV=1 schtasks /Create /TN homelab-offsite-backup /SC DAILY /ST 21:30 /TR "\"C:\Program Files\Git\bin\bash.exe\" -l \"<WRAPPER>\"" /F
```

Restore sem o cluster, num Postgres avulso (no Linux, `-v "$PWD/dr:/dr:ro"` no lugar do `cygpath`):

```bash
mkdir -p dr
age -d -i ~/.config/homelab-k8s/age-identity.txt -o dr/dev.dump ~/OneDrive/homelab-backups/tasks-dev/<ARQUIVO>.dump.age
img=$(grep -ho 'ghcr.io/[^ ]*/postgres:[^ ]*@sha256:[0-9a-f]*' k8s/base/postgres-statefulset.yaml)
docker run -d --name dr-test -e POSTGRES_HOST_AUTH_METHOD=trust -v "$(cygpath -w "$PWD/dr"):/dr:ro" "$img"
until docker exec dr-test pg_isready -h 127.0.0.1 -U postgres; do sleep 1; done
docker exec dr-test createdb -U postgres tasks
MSYS_NO_PATHCONV=1 docker exec dr-test pg_restore -U postgres -d tasks --no-owner --no-acl --exit-on-error /dr/dev.dump
docker rm -f dr-test
rm -f dr/dev.dump && rmdir dr
```

O `.gitignore` ignora `dr/`, `*.dump`, `*.age` e `homelab-ca.crt`, para um dump decifrado ou o certificado da CA não entrarem num commit por engano.

Medido:

- A primeira execução cifrou 3 dumps (2 do dev, 1 do prod), de 3,5 KB cada, em arquivos `.age` de cerca de 5,2 KB. A segunda não copiou nada.
- A tarefa agendada, disparada com `schtasks /Run`, terminou com resultado 0.
- O dump do dev, decifrado do OneDrive, foi restaurado num container avulso em 6 s, contando a subida do Postgres. Voltou com 6 tarefas e id máximo 13, os mesmos números do banco vivo.
- O state decifrado teve o mesmo sha256 do original.
- Com `default` (sem PVC) e `tasks-dev` na mesma rodada, num destino com espaço no nome e `KEEP=1`: o `tasks-dev` e o state foram copiados, a retenção deixou só o dump mais novo, o `.partial` deixado de propósito sumiu e o script terminou com código 1.
- Logo depois do apply que ligou o coletor, sem a série, o `OffsiteBackupMetricAbsent` ficou pending. A tarefa disparada com `schtasks /Run` copiou o state e 6 dumps, terminou com resultado 0 e gravou o mesmo horário do `last-success`. O Prometheus leu a série com 27 s de idade, e o alerta pendente saiu 1 min 25 s depois da gravação, sem disparar.

### Upgrade de versão major

Ensaio de 18.7 para 19.0 num namespace descartável, com o 19 num PVC novo. A imagem do 18 em diante guarda os dados em `/var/lib/postgresql/<major>/docker`, então trocar só a tag sobre o mesmo PVC subiria um banco vazio em outro diretório. Antes de qualquer upgrade, confira os dois lados com `SHOW data_directory` e `SHOW data_checksums`. No ensaio, foram `18/docker` e `19/docker`, ambos com checksums ligados. O ensaio foi feito antes da imagem de uma camada: o `images/postgres/Dockerfile` fixa `PATH`, `PG_MAJOR` e `PGDATA` em 18 e, numa troca de major, os três mudam à mão ([ADR 0016](docs/adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)).

O dump usa o cliente da versão nova, rodando no pod do 19, e vai direto para o `pg_restore`:

```bash
kubectl exec -n <NS> <POD_19> --context k3d-homelab -- sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h <SERVICO_18> -U postgres -d tasks -Fc | pg_restore -U postgres -d tasks --exit-on-error'
```

Com 500 mil linhas (63 MB), as 3 rodadas levaram 2,2 s, 2,4 s e 2,4 s. Contagem e `md5` de todas as linhas ficaram iguais nos dois lados, e o próximo id no 19 foi 500001, o que mostra que a identidade foi copiada. Com as escritas paradas durante a cópia, o RPO é zero e o RTO é a cópia mais a troca do serviço.

## Senhas do Postgres

O Terraform gera as senhas dos papéis `tasks` e `postgres` de cada ambiente e grava no Secret `postgres` do namespace por campo *write-only* ([ADR 0007](docs/adr/0007-senhas-do-postgres-pelo-terraform-write-only.md)). O initdb usa as senhas só na primeira inicialização do volume, então trocar a senha exige mudar os papéis no banco.

Para trocar as senhas de um ambiente:

1. Subir o número do ambiente em `postgres_password_revisions` (`infra/terraform/variables.tf`), abrir PR e, depois do merge, rodar `terraform apply`.
2. Aplicar as senhas novas nos papéis e reiniciar a API no mesmo bloco. O valor sai do Secret e entra no `psql` por stdin, sem aparecer na tela. O `SET log_min_error_statement` evita que um `ALTER ROLE` com erro grave a senha no log do Postgres. Entre o `ALTER ROLE` e o fim do rollout, as conexões novas da API falham e o `/ready` responde 503.

```bash
ns=tasks-dev
{ printf '%s\n' "SET log_min_error_statement = panic;"
  kubectl get secret postgres -n "$ns" --context k3d-homelab -o go-template='\set app {{index .data "password" | base64decode}}{{"\n"}}\set su {{index .data "superuser-password" | base64decode}}{{"\n"}}'
  printf '%s\n' "ALTER ROLE tasks PASSWORD :'app';" "ALTER ROLE postgres PASSWORD :'su';"
} | kubectl exec -i -n "$ns" postgres-0 --context k3d-homelab -- psql -X -q -v ON_ERROR_STOP=1 -U postgres -d postgres >/dev/null &&
kubectl rollout restart deployment/tasks-api -n "$ns" --context k3d-homelab &&
kubectl rollout status deployment/tasks-api -n "$ns" --context k3d-homelab
```

3. Rodar o `smoke.sh` do ambiente.

O `pg_hba.conf` da imagem aceita conexões locais e por `127.0.0.1` sem senha. Para conferir a senha do Secret, conecte pelo IP do pod:

```bash
kubectl get secret postgres -n "$ns" --context k3d-homelab -o go-template='{{index .data "password" | base64decode}}' |
  kubectl exec -i -n "$ns" postgres-0 --context k3d-homelab -- sh -c 'read -r p || true; PGPASSWORD="$p" psql -X -h "$(hostname -i)" -U tasks -d tasks -tAc "select current_user"'
```

## Observabilidade

| O quê | Onde |
| --- | --- |
| Grafana | http://grafana.localhost:8080, usuário `admin`, senha no Secret `grafana-admin` (o comando sai em `terraform -chdir=infra/terraform output -raw grafana_admin_password_command`). Para trocar a senha, suba o default de `grafana_admin_password_revision` em `infra/terraform/variables.tf` num PR, rode o apply depois do merge e em seguida `kubectl rollout restart deploy/kube-prometheus-stack-grafana -n monitoring --context k3d-homelab`, porque o Grafana só lê a senha ao iniciar |
| Dashboard da API | Grafana, "Tasks API": req/s por rota, % de 5xx, latência p95, pods prontos e logs, com seletor de ambiente |
| Métricas da API | `prometheus-flask-exporter` na porta 9100, agrupadas por rota (`url_rule`) para não criar uma série por id |
| Métricas do Ingress | Traefik, por `PodMonitor` |
| Alertas | 153 regras de alerta em 19/12/2026 (UTC), com o chart 94.5.0: 134 padrão do kube-prometheus-stack, como `KubePodCrashLooping` e `KubePersistentVolumeFillingUp`, com `runbook_url` para os runbooks do prometheus-operator; e 19 deste projeto, em `additionalPrometheusRulesMap`: a queima do orçamento de erro dos SLOs do prod ([SLOs](#slos)), `TasksApiNoReplicasAvailable`, `TasksApiTargetDown`, `TraefikMetricsDown`, `PodStuckCreateContainerError`, `NamespaceAdmissionLabelMissing` ([Quebra de vidro](#quebra-de-vidro)), `CertificateExpiringSoon` e `CertManagerMetricsAbsent` ([TLS](#tls)), os três do Argo CD ([Argo CD](#argo-cd)) e os cinco de backup ([Backup agendado](#backup-agendado) e [Cópia fora do cluster](#cópia-fora-do-cluster)). Todos aparecem em Alerting no Grafana e no Prometheus e passam pelo Alertmanager ([Roteamento de alertas](#roteamento-de-alertas)). Cada alerta do projeto leva a anotação `runbook_url`, que aponta para a seção dele em [`docs/runbooks`](docs/runbooks) |
| Logs | Alloy lê os logs de todos os pods pela API do Kubernetes e envia ao Loki com os labels `namespace`, `pod`, `container` e `app` |

Consultas úteis no Explore:

```promql
sum by (url_rule, method) (rate(flask_http_request_duration_seconds_count{namespace="tasks-dev"}[5m]))
```

```logql
{namespace="tasks-dev", app="tasks-api"} |= "POST /tasks"
```

### SLOs

Os dois SLOs valem para o `tasks-prod` e são medidos no Traefik, que registra cada resposta que devolve, inclusive o 503 de quando nenhum pod está pronto, o 499 de quando o cliente desiste antes da resposta e o 429 do rate limit. As métricas são as do router, ligadas por um `HelmChartConfig` do Traefik do K3s em `infra/terraform/traefik.tf` (`addRoutersLabels`). A primeira versão usava as métricas do service, e com a API escalada a zero o Traefik respondeu 503 a 20 req/s sem que nenhum deles aparecesse em `traefik_service_requests_total`: o 503 só ficava na métrica do entrypoint, que mistura dev e prod. A razão de erro do SLO ficou em 0 durante a queda inteira. A métrica do router registra o mesmo 503 com o label `service` da API:

| SLO | SLI | Meta em 30 dias | Orçamento de erro |
| --- | --- | --- | --- |
| Disponibilidade | Respostas fora de 5xx, 499 e 429 sobre o total (`traefik_router_requests_total`) | 99,5% | 0,5% das requisições |
| Latência | Requisições fora de 5xx, 499 e 429 respondidas em até 300 ms (bucket `le="0.3"` de `traefik_router_request_duration_seconds`) | 99% | 1% das requisições fora de 5xx, 499 e 429 |

As regras olham só o service da API (`tasks-<namespace>-tasks-api-http@kubernetes`). O router que redireciona HTTP para HTTPS tem outro label `service`, e no dev a série dele tem 302 e 307; se entrasse na conta, cada redirecionamento contaria como resposta boa. O 499 entrou como erro depois da rodada 3 de [HPA sob carga](#hpa-sob-carga): o k6 registrou 41 timeouts, o Traefik registrou 499 e nenhum 5xx, e a razão de erro ficou em 0. Duas coisas continuam fora da medição. Uma conexão que cai antes de chegar ao Traefik, como os 29 EOF da mesma rodada, não aparece em métrica nenhuma dele. E o Traefik tem uma réplica: se ele cai, o prod para e os SLOs ficam sem dado, então quem avisa é o `TraefikMetricsDown`, que é `critical`.

De onde vêm as metas e o que acontece quando um alerta de queima dispara está na [ADR 0013](docs/adr/0013-politica-de-orcamento-de-erro.md).

As regras de gravação calculam as duas razões e a taxa de requisições por namespace em janelas de 5 min, 30 min, 1 h, 2 h, 6 h e 1 dia (`tasks_api:slo_errors:ratio_rate1h`, `tasks_api:slo_slow:ratio_rate5m` e assim por diante). Os alertas seguem o modelo de várias janelas e várias taxas de queima do SRE Workbook do Google:

| Alerta | Condição | Severidade |
| --- | --- | --- |
| `...BudgetBurnFast` | Queima 14,4 vezes acima do previsto em 1 h e em 5 min, ou 6 vezes em 6 h e em 30 min | `critical` |
| `...BudgetBurnSlow` | Queima 3 vezes acima do previsto em 1 dia e em 2 h | `warning` |

A latência deixa de fora os 5xx, os 499 e os 429, que já contam contra a disponibilidade. O 503 que o Traefik devolve na hora, sem pod pronto, e o 429 do rate limit, contados como requisições rápidas, fariam a latência parecer melhor justo quando o serviço recusa trabalho. O 429 conta como erro porque o limite é do host, não do cliente: quem passa dele gasta a cota de todos ([ADR 0006](docs/adr/0006-rate-limit-global-por-host.md)). Os buckets do histograma ficam fixos em `traefik.tf` (`0.1,0.3,1.2,5.0`, os padrões do Traefik), porque a regra depende do bucket de 300 ms existir. A janela curta faz o alerta parar logo depois que o problema acaba. Cada par também exige um mínimo de 50 requisições na janela longa (na latência, 50 fora de 5xx, 499 e 429, porque a razão só olha essas), para um smoke com um 503 entre cinco chamadas não acordar ninguém. Uma falha contínua com pouco tráfego ainda dispara: com 30 requisições por hora, todas 5xx, o par de 6 h passa do piso depois de cerca de 1 h 40 min de falha, e o alerta rápido sai. O Prometheus guarda 3 dias, então o orçamento restante do mês não é calculado; os fatores de queima usam a conta de 30 dias.

O CI roda `promtool check rules` e `promtool test rules` com `tests/prometheus/tasks-api.test.yml`: 10% de 5xx no prod dispara os dois alertas de disponibilidade, 2% dispara só o lento, 0,2% não dispara, 100% de 5xx com 30 requisições por hora fica abaixo do piso aos 70 min e dispara os dois às 7 h, 50% de 5xx no dev não alerta, um terço das requisições acima de 300 ms dispara os dois de latência, 50% de 503 rápidos não escondem 10% de requisições lentas entre as outras, 20% de 499 dispara os dois de disponibilidade e nenhum de latência, 80% de 429 rápidos disparam o rápido de disponibilidade sem esconder 25% de respostas 200 lentas, e dez vezes mais 302 no router de redirecionamento não escondem 10% de 5xx nem 20% de requisições lentas. Três casos olham o tempo. Depois de 2 h a 20 req/s, os erros começam entre os minutos 120 e 121 e o alerta rápido sai no minuto 126, 6 min depois. Depois de 7 h a 20 req/s, com a janela de 6 h sem erros, a razão de 6 h fica em 1,9% e só o par de 1 h dispara, no minuto 427, 7 min depois do primeiro erro. E depois de 10 min de queda, ele some entre 25 e 35 min após a volta (o teste confere os dois limites), quando a janela de 30 min esvazia, mesmo com a razão de 1 h ainda em 17%. Para outras taxas de erro, a condição do par de 1 h fica verdadeira depois de `0,072 × 60 min ÷ taxa de erro` (4,3 min com tudo falhando, 43 min com 10%), mais o `for` de 2 min. `TraefikMetricsDown` dispara como `critical` 5 min depois que o Prometheus para de coletar o Traefik, porque sem essa coleta nenhum alerta de SLO dispara e os pods da API continuam prontos; o teste derruba o `up` do Traefik e confere o alerta. `TasksApiTargetDown` passou de `critical` para `warning`: ele indica perda de coleta da API, e a perda de tráfego já aparece nos alertas de SLO. O `loadtest/hpa.js` usa as mesmas metas como limites do k6 (`p(99)<300` e `rate<0.005` de falhas). O painel de 5xx do dashboard também lê as métricas de router.

Os outros alertas têm testes em `tests/prometheus/homelab.test.yml`: ausência das métricas do Argo e do cert-manager por 15 min, Application fora de sync por 1 h ou degradada por 10 min (`Progressing` não conta), certificado com 19 dias de validade (com 25 não), backup sem sucesso há 26 h no namespace que já teve sucesso e no que nunca teve, job de backup falhado só nas 26 h depois do início e pod em `CreateContainerError` por 10 min. Tirar da regra o filtro de 26 h do job falhado, ou o `unless` do backup que nunca teve sucesso, faz o teste falhar.

Medido em 14/12/2026:

- `loadtest/hpa.js` no prod, 300 req/s por 180 s: 0 erros e p99 de 299 ms no k6, com 46 iterações descartadas. No Prometheus, a janela de 5 min chegou a 3,15% de requisições acima de 300 ms; a de 1 h, com 54.488 requisições, ficou em 0,74%, dentro do orçamento de 1%. Nenhum alerta de SLO disparou. Foi uma rodada só; nas [cinco seguintes](#cinco-rodadas-com-o-liveness-atual), o p99 variou de 62 ms a 7,7 s e o alerta lento de latência disparou.
- Os 299 ms do k6 e os 3,15% do Traefik medem coisas diferentes. O p99 do k6 é do cliente e cobre os 180 s da fase de carga, e dizer que ele é de 299 ms equivale a dizer que cerca de 1% das requisições passou disso. Os 3,15% são o maior valor de uma janela deslizante de 5 min no servidor. A de 1 h contém a rodada inteira e fica em 0,74%, coerente com o k6. O bucket de 300 ms existe no histograma (`le="0.3"`, em `traefik.tf`) e a regra de gravação lê esse bucket sem interpolar, então interpolação não entra na diferença. Para ver o efeito da janela, a rodada 1 de 20/12 ([abaixo](#cinco-rodadas-em-2012-com-a-verificação-de-imagem)) passou pela mesma regra: `tasks_api:slo_slow:ratio_rate5m` chegou a 19,5% às 12:58:30 UTC, quando a janela só continha o começo da rodada, e ficou em 7,56% quando passou a conter a rodada toda. A diferença de 14/12 não foi isolada: as séries daquele dia já saíram da retenção de 3 dias, e não dá para dizer quais requisições compuseram os 3,15%.
- Primeira queda no prod, com 20 req/s: a API foi escalada a zero às 11:25:34 UTC e o `TasksApiAvailabilityBudgetBurnFast` chegou ao sink 177 s depois. A série de router do Traefik tinha sido criada às 11:21:58, 3,6 min antes, então todas as janelas, de 5 min a 1 dia, viam a mesma história curta, e esse número não mede a detecção numa série estável. O alerta rápido chegou como `resolved` com `endsAt` às 11:58:29, 29,5 min depois da volta da API, quando a queda saiu da janela de 30 min.
- Segunda queda, às 14:54:05 UTC, depois de 1 h a 20 req/s (71.981 requisições na janela de 1 h):

  | Evento | Horário (UTC) | Desde o início |
  | --- | --- | --- |
  | API escalada a zero; o Traefik passa a responder 503 | 14:54:05 | 0 |
  | `TasksApiAvailabilityBudgetBurnFast` em `pending` | 14:55:30 | 1 min 25 s |
  | `...BurnFast` em `firing` | 14:57:30 | 3 min 25 s |
  | `TasksApiNoReplicasAvailable` (`critical`) no sink | 14:57:34 | 3 min 29 s |
  | `...BurnFast` no sink | 14:58:29 | 4 min 24 s |
  | API de volta com 2 réplicas | 14:58:59 | 4 min 54 s |
  | `...BurnSlow` ativo e calado pelo `...BurnFast` no Alertmanager (`suppressed`, nada no sink) | 15:10:29 | 16 min 24 s |
  | `...BurnFast` resolvido (`endsAt`) | 15:28:29 | 29,5 min depois da volta da API |
  | `...BurnSlow` chega ao sink, sem o `critical` para calar | 15:31:28 | |
  | `...BurnFast` chega ao sink como `resolved` | 15:33:28 | preso no `group_interval` de 5 min |

  Quem disparou foi o par de 6 h: a primeira queda ainda estava na janela de 6 h (razão de 5,6% às 14:55:30), e a de 30 min passou de 3% em 1,5 min. O par de 1 h chegou a 6,8% às 14:58:30, abaixo dos 7,2%, quando a API voltou. Então 4 min 24 s é o tempo para uma segunda queda dentro de 6 h. Numa primeira queda, com a janela de 6 h limpa, vale o caso do promtool com 7 h de tráfego: 7 min do primeiro erro ao `firing`, mais a coleta e o `group_wait` de 30 s até o receiver. Nos dois casos, o alerta da causa (`TasksApiNoReplicasAvailable`, `for: 2m`) chega antes do de SLO. O k6 contou 108.301 requisições, 5.745 delas fora de 2xx, todas na janela da queda.
- A primeira tentativa desse teste usou as métricas de service do Traefik e não disparou nada, como descrito no começo desta seção.

### Roteamento de alertas

O Alertmanager do kube-prometheus-stack agrupa por `alertname` e `namespace`, aplica os `inhibit_rules` padrão do chart (um `critical` cala o `warning` do mesmo alerta) e mais um para os SLOs: os alertas de burn rate levam o label `slo` (`availability` ou `latency`), e o `...BudgetBurnFast` cala o `...BudgetBurnSlow` do mesmo SLO e namespace enquanto está ativo. Uma queda ainda chega como dois alertas, a causa (`TasksApiNoReplicasAvailable`) e o sintoma (`...BurnFast`), e o `...BurnSlow` pode chegar depois que o rápido resolve, como na tabela acima. Tudo vai para um único receiver, `sink`: um webhook em Python da biblioteca padrão (`infra/terraform/files/alert-sink.py`) que grava cada alerta como uma linha JSON no próprio log. O Loki coleta esse log como o de qualquer pod. `Watchdog` e `InfoInhibitor` vão para o receiver `null`. `TasksApiNoReplicasAvailable` é `critical` no prod e `warning` no dev, onde os alertas de SLO não valem. O receiver é um log dentro do cluster: ninguém recebe mensagem e, se o Prometheus ou o Alertmanager pararem, nada de fora percebe.

O CI valida a configuração com `amtool check-config` e testa as rotas com `amtool config routes test`: os alertas de backup e de API caem no `sink` e o `Watchdog` no `null`.

Medido em 14/12/2026 no dev, com a API escalada a zero às 10:35:38 UTC:

| Evento | Horário (UTC) | Depois do passo anterior |
| --- | --- | --- |
| `TasksApiNoReplicasAvailable` chega ao sink como `firing` | 10:38:40 | 182 s: o `for: 2m` da regra, mais a coleta e a avaliação a cada 30 s e o `group_wait` de 30 s |
| API de volta com 1 réplica | 10:38:43 | 3 s |
| O mesmo alerta chega como `resolved` | 10:43:39 | 296 s, preso no `group_interval` de 5 min |

```bash
kubectl logs deploy/alert-sink -n monitoring --context k3d-homelab
```

## Segurança

| Camada | Controle |
| --- | --- |
| Rede do host | O load balancer do k3d e a API do Kubernetes escutam só em `127.0.0.1` |
| Transporte | HTTPS na API com certificado de 90 dias de uma CA local restrita a `localhost` e `127.0.0.0/8`; HTTP redireciona para HTTPS ([TLS](#tls)) |
| Pods | Pod Security Standard `restricted` nos dois namespaces da aplicação; containers sem root, sem capabilities, com `seccomp` `RuntimeDefault` e sistema de arquivos raiz somente leitura (API e Postgres); sem token de ServiceAccount montado |
| Pods da plataforma | `enforce` do Pod Security por namespace, no Terraform: `restricted` em `argocd`, `cert-manager`, `cosign-system` e `monitoring`. O chart do policy-controller 0.10.8 não define `runAsNonRoot` nem `seccomp` por padrão, então os values preenchem os dois no webhook e no job de limpeza de leases. A imagem do job, `cgr.dev/chainguard/kubectl:latest-dev` no chart, fica fixada por digest, como a do webhook; antes de subir o `enforce`, o `kubectl label --dry-run=server` não listou nenhum pod em violação, e as imagens do prod continuaram sendo verificadas (assinada admitida, sem política recusada); `privileged` só no namespace `node-exporter`, que tem apenas o DaemonSet do node-exporter, porque ele usa rede, PID e diretórios do host (com `warn` e `audit` em `baseline`). O Alloy roda sem root e sem capabilities, e lê os logs pela API do Kubernetes, sem diretório do host. A raiz do sistema de arquivos dele é só leitura; as posições de leitura dos logs ficam num `emptyDir` em `/tmp/alloy` e sobrevivem a um restart do container, não à troca do pod. O node-exporter usa a rede do nó, onde NetworkPolicy não se aplica; a porta 9100 dele fica aberta na rede do nó. Conferido com dry-run no servidor dos templates dos charts, hooks incluídos, e com o restart de um Deployment de cada namespace |
| Rede do cluster | Entrada e saída bloqueadas por padrão nos namespaces da aplicação. A API recebe do Traefik e do Prometheus e só sai para o Postgres e o DNS; o Postgres só recebe da API e do job de backup, que só sai para o Postgres e o DNS. No `monitoring`, Loki, Prometheus e Grafana só aceitam os pods que precisam deles. Em `argocd`, `cert-manager`, `cosign-system` e `monitoring`, a entrada é bloqueada por padrão (`infra/terraform/platform-netpol.tf`): ficam abertas a porta dos webhooks de admissão (10250 do cert-manager, 8443 do policy-controller, 10250 do Prometheus Operator), que o kube-apiserver chama pela rede do nó; a de métricas do cert-manager, só para o Prometheus; e, no Argo CD, as políticas do chart entre controller, repo-server e redis, com métricas só a partir do `monitoring`. O `argocd-server` não recebe de nenhum pod; a UI abre por `port-forward`, que entra pelo kubelet. A saída também é bloqueada por padrão nesses quatro namespaces. Todo pod fala com o DNS, com o API server (porta 6443 na rede dos nós, fixada pelo `subnet` do `cluster/k3d.yaml`) e com os pods do próprio namespace. Só o `argocd-repo-server` e o webhook do policy-controller saem para a internet, e só pela 443; a regra é por IP, então vale para qualquer endereço público nessa porta, e exclui as faixas privadas, CGNAT e link-local. O Prometheus alcança pods de qualquer namespace e as portas 9100 e 10250 dos nós; o que limita as portas é a entrada bloqueada nos namespaces de destino. O Grafana, o Loki e o Alloy ficaram sem saída para a internet, então o envio de estatísticas, a checagem de atualização e os plugins pré-instalados do Grafana estão desligados nos values. Uma `precondition` no Terraform falha o plan se algum IP de nó ficar fora do `node_cidr`. Depois de reiniciar todos os pods da plataforma: 29 de 29 targets `up`, refresh do Argo sem erro, imagem assinada admitida, imagem sem política recusada e 284 linhas no Loki em 2 min. Do `argocd-server`, o GitHub na 443 e o Postgres do prod ficam bloqueados; o repo-server não sai pela 22 |
| Entrada | *Rate limit* no Traefik (`Middleware` `tasks-api-ratelimit`): média de 400 req/s com *burst* de 200 por host; o excedente recebe 429. O load balancer do k3d repassa a conexão em L4 e esconde o IP do cliente, então o limite vale para o tráfego somado de cada ambiente e não segura um cliente que varie o `Host` (maiúsculas ou porta abrem outro balde). Em 3 rodadas de 10 s a 800 req/s no dev, passaram 4.197, 4.201 e 4.193 requisições (400 × 10 + 200) e o resto voltou 429; a 300 req/s, a taxa do teste de HPA, nenhum 429 em 3 rodadas. O valor fica acima da capacidade medida: a 300 req/s, abaixo dele, o p99 do k6 já passou de 300 ms em 3 de 5 rodadas em 14/12 e em 1 de 5 em 20/12 ([HPA sob carga](#hpa-sob-carga)). A latência entre 300 e 800 req/s não foi medida. O limite corta uma enxurrada, mas não mantém o SLO de latência |
| Banco | A API conecta com o papel `tasks`, sem superuser e dono apenas do banco `tasks`. O mesmo papel roda as migrations e é dono das tabelas, então a API consegue alterar ou apagar o próprio esquema; um papel só com DML para a API ficou fora do escopo |
| Aplicação | SQL parametrizado, validação de entrada, limite de 16 KiB por requisição, erros de banco viram 503 sem detalhe interno, métricas fora do Ingress |
| Segredos | Nenhuma senha no Git nem no state do Terraform (campos *write-only*); Secrets cifrados no datastore do K3s (`--secrets-encryption`). Os charts do Alloy, do Grafana, do Loki e do kube-state-metrics davam às suas ServiceAccounts leitura de Secrets em todo o cluster, e o do Alloy também leitura dos nós e do `/metrics` do API server. O Alloy ficou só com pods, logs e namespaces; o sidecar do Grafana, com uma Role que lê só ConfigMaps do `monitoring`; o Loki, sem o sidecar de regras, que este projeto não usa; e o kube-state-metrics, sem os coletores de Secrets e ConfigMaps. Conferido com `kubectl auth can-i get secrets` e `list secrets` nos namespaces `tasks-prod`, `cert-manager`, `argocd` e `monitoring`: `no` para os quatro; para o Alloy, `no` também em `nodes`, `nodes/metrics`, `nodes/proxy` e `/metrics`. Continuam lendo Secrets em todo o cluster os componentes que dependem deles: Traefik e cert-manager (certificados TLS), prometheus-operator (configuração do Prometheus e do Alertmanager), policy-controller (só `get`), os controladores do próprio Kubernetes e as ServiceAccounts do helm-controller do K3s que instalam o Traefik, com `cluster-admin`. Em 15/12/2026, o gitleaks 8.30.1 varreu as branches do repositório, 217 commits sem contar os merges (142 na `main`), e não achou segredo |
| Imagem | No `tasks-prod`, a API e o Postgres só entram com a proveniência do CI deste repositório ([Verificação de imagem](#verificação-de-imagem)). Fora dos namespaces da API, as 25 imagens da plataforma vêm pela versão de cada chart, que aponta para uma tag, e o Renovate proporia as atualizações, se o app estivesse instalado (hoje elas mudam à mão); uma tag reescrita no registry só entraria na próxima troca de pod, e a política de admissão não vale nesses namespaces. A imagem do nó, que roda todo o resto, é fixada por digest no `cluster/k3d.yaml`. Base fixada por digest. Em cima dela, o Dockerfile atualiza glibc, OpenSSL e zstd pelo apt, porque o digest atual do `python:3.13-slim` ainda traz as versões com CVE; isso deixa o build dependente do espelho do Debian. A linha sai no PR do Dependabot que trouxer um digest da base com essas versões, conferido com o Trivy na base. Dependências Python diretas e transitivas com hash em `app/requirements.txt`, gerado pelo `pip-compile` e instalado com `--require-hashes --no-deps`; sem pip no runtime. O Postgres é a imagem oficial fixada por digest em `images/postgres/Dockerfile`, sem o `gosu` (30 HIGH e 1 CRITICAL na stdlib do Go; Trivy 0.77.0, 20/12/2026) nem a chave `ssl-cert-snakeoil`, e passa pelo mesmo scan, SBOM e atestado ([ADR 0016](docs/adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)). O Trivy escaneia o digest depois do push; com vulnerabilidade HIGH ou CRITICAL que tenha correção, a imagem fica no GHCR sem atestado e o prod a recusa. A proveniência SLSA e um SBOM SPDX gerado pelo syft a partir do digest publicado são atestados e assinados via Sigstore pelo mesmo workflow, e o CI confere os dois com `gh attestation verify`. A proveniência vai para o GHCR, onde o policy-controller a lê; o SBOM fica no armazenamento de atestados do GitHub; o SBOM do BuildKit também fica no registry, sem assinatura |
| Repositório | Actions fixadas por SHA; `GITHUB_TOKEN` só leitura, menos no `image` (`packages: write`) e no `attest` (`packages: write`, `id-token: write`, `attestations: write`), e nos equivalentes `postgres-image` e `postgres-attest`; Dependabot para pip, o Dockerfile da API e o do Postgres, as imagens dos manifestos em `k8s/base`, Actions e providers, com 3 dias de espera (`cooldown`) antes de propor uma versão nova; `renovate.json` para o que ele não vê (versões no `env` dos workflows, charts do Terraform, imagens dos testes e do K3s), cada uma marcada com um comentário `# renovate:`, só com o gerenciador regex para não duplicar PRs, e com a mesma espera de 3 dias (`minimumReleaseAge`). Versões sem data de publicação, como as do quay.io, passam sem esperar (`timestamp-optional`); com o padrão, o Renovate nunca as proporia. Os dois regex foram conferidos em Python contra os arquivos (25 versões, uma por comentário) e a config contra o schema do Renovate; o app do Renovate ainda não está instalado no repositório, e até lá essas versões sobem à mão; CodeQL pelo *default setup* do GitHub, sem workflow no repositório; secret scanning com push protection e `main` protegida |

Para verificar a origem de uma imagem publicada:

```bash
gh attestation verify oci://ghcr.io/theunrealryan/homelab-k8s/tasks-api:sha-<SHA> -R theunrealryan/homelab-k8s \
  --signer-workflow theunrealryan/homelab-k8s/.github/workflows/ci.yml --source-ref refs/heads/main
```

Limites conhecidos: a API não tem autenticação, e o Grafana continua em HTTP. A conexão da API com o Postgres não usa TLS: o Postgres roda com `ssl` em `off`, e as duas conexões do papel `tasks` aparecem sem SSL no `pg_stat_ssl`, no dev e no prod. Pela NetworkPolicy, só a API e o job de backup do mesmo namespace chegam na porta do Postgres. A API e o initContainer `migrate` conectam com o mesmo papel do Postgres, `tasks`, dono do banco `tasks` (`PGUSER=tasks` no ConfigMap e `PGPASSWORD` do Secret `postgres`, em `k8s/base/api-deployment.yaml`; `CREATE DATABASE tasks OWNER tasks` em `k8s/base/postgres-initdb.sh`), e por isso a API tem permissão de DDL em runtime. As senhas chegam aos containers como variáveis de ambiente vindas do Secret `postgres`; no container do Postgres, isso inclui a do superusuário. Como reportar uma vulnerabilidade está em [SECURITY.md](SECURITY.md).

## CI

`.github/workflows/ci.yml`, em todo PR e push na `main`:

| Job | O que faz |
| --- | --- |
| `app` | pytest com Postgres 18 como *service container*; falha abaixo de 90% de cobertura de linhas |
| `manifests` | Renderiza os dois overlays e valida com kubeconform (inclui o schema do `ServiceMonitor`); confere o label de verificação de imagem no namespace do prod, que o StatefulSet, o CronJob de backup e o serviço do CI usam a mesma imagem do Postgres do GHCR deste repositório (nenhum `image: postgres:` oficial sobra) e que o template da política tem o glob do Postgres. Também roda `promtool check rules` e os testes de regras de `tests/prometheus/` ([SLOs](#slos)), e o health check em Lua do PVC no CLI do Argo CD contra os manifestos de `tests/argocd-health/` e compara o status com o prefixo de cada arquivo. O shellcheck, fixado por digest, roda em todos os `.sh` versionados com `--severity=warning`, então só aviso ou erro reprova o job. O Trivy, na mesma imagem fixada por digest do scan da imagem, procura configuração insegura HIGH ou CRITICAL nos dois overlays renderizados, no `infra/terraform`, no Dockerfile da API e no do Postgres (`images/postgres`), e segredos no repositório; qualquer achado reprova o job. As exceções ficam em `.trivyignore.yaml`, cada uma presa ao arquivo onde aparece e com validade até 14/06/2027, quando o achado volta a reprovar o job: o `KSV-0109` no ConfigMap do initdb dos dois overlays, que casa com a palavra `PASSWORD` do `CREATE ROLE`, e o `KUBE-0002` no `platform-internet-egress.tf`, a única saída para `0.0.0.0/0` (TCP 443, sem faixas privadas). O motivo de cada uma está no arquivo. A exceção vale para o arquivo todo: outro ConfigMap com `PASSWORD` nos overlays, ou outra saída para `0.0.0.0/0` naquele `.tf`, também passaria até a validade. A imagem do Postgres não é atualizada pelo Dependabot: ele atualiza só a base em `images/postgres/Dockerfile`, e a referência nos três arquivos muda à mão depois que o CI publica e atesta o digest. O PR que atualiza o digest da base Python também nasce vermelho: o passo que compara a base do `app/Dockerfile` com a do alert-sink exige o mesmo digest em `infra/terraform/variables.tf`. Também falha se `enable-oci11` aparecer com valor diferente de `"false"` em `infra/terraform/values/policy-controller.yaml` e, em PR, se algum arquivo do chart `image-policies` (fora o `Chart.yaml`) mudar sem a `version` do `Chart.yaml` mudar, porque o provider do Helm só aplica mudança no chart local quando a versão sobe |
| `admission-policy` | Em PR e push, só quando mudam `infra/terraform/charts/image-policies/`, `infra/terraform/values/policy-controller.yaml` ou o `ci.yml` (o job `admission-changes` decide, como o `changes` do `bootstrap`). Baixa o `tester-linux-amd64` da v0.15.1 do policy-controller, confere o sha256 fixado no workflow e o do `policy-controller_checksums.txt` da release, renderiza o chart com `helm template` para este repositório e roda o tester sem `-enable-oci11`: a imagem da API e a do Postgres fixadas no overlay do prod passam, e a `tasks-api` `sha-9484d6d`, sem bundle, é negada com `no valid bundles exist in registry`. O tester lê o GHCR público sem credencial. Só `contents: read` |
| `terraform` | `fmt -check`, `init -backend=false -lockfile=readonly` e `validate`; um provider ou hash que falte no `.terraform.lock.hcl` reprova o job em vez de mudar o arquivo |
| `e2e` | Cria o cluster com o mesmo `cluster/k3d.yaml`, importa a imagem, aplica o overlay dev sem o component de TLS (o e2e fica em HTTP, sem cert-manager), roda o `smoke.sh` e depois 30 s de carga a 50 req/s com k6 (`loadtest/ci.js`), tudo pelo Traefik. O job falha se mais de 1% das requisições der erro ou se o k6 descartar iterações; a latência sai no log só como informação |
| `bootstrap` (workflow separado) | Em todo PR, sob demanda e pelo cron de segunda-feira às 09h UTC, que roda pela primeira vez em 21/12/2026. Em PR, o job `changes` só libera o job `from-scratch` se o PR muda `cluster/k3d.yaml`, `infra/terraform/`, `k8s/`, `scripts/` ou o workflow. O `from-scratch` sobe tudo do zero num runner vazio com o `bootstrap.sh` e falha se o sync do prod ou um dos smokes falhar; em falha, imprime pods, o Application e os eventos. Ainda não é check obrigatório da `main`; vira bloqueante quando entrar nas regras |
| `image` | Só na `main`: build e push no GHCR com a tag `sha-<SHA>` e SBOM, depois scan com Trivy do digest que foi publicado. Sem permissão de OIDC. O build não usa o cache do Actions: o conteúdo do cache não é assinado nem verificado, e qualquer job da `main` grava no escopo que o build leria. Uma camada vinda do cache entraria na imagem atestada sem o `RUN` rodar de novo |
| `attest` | Só depois do `image` passar: atestado de proveniência do digest escaneado e `gh attestation verify` com o mesmo repositório e workflow que a promoção confere. Uma imagem reprovada no scan fica no GHCR sem atestado, e o policy-controller do prod a recusa. O SBOM chega como artefato do job `sbom` e é atestado aqui. Com `id-token: write` rodam só actions do próprio GitHub (`actions/attest` e `actions/download-artifact`) e ferramentas que já vêm no runner: `docker login` para o GHCR, `gh` e `jq` |
| `sbom` | Gera o SBOM SPDX do digest publicado com o `anchore/sbom-action`, só com `packages: read`. Fica fora do `attest`, porque a identidade OIDC desse job é a que o policy-controller aceita |
| `postgres-check` | Constrói `images/postgres` e reprova se o Trivy achar HIGH ou CRITICAL com correção, ou segredo, na imagem. Sobe o container, confere que roda como UID 999, que aceita conexão e que não tem `gosu` nem a chave do `ssl-cert-snakeoil` |
| `postgres-image`, `postgres-sbom`, `postgres-attest` | Mesmo desenho dos jobs `image`, `sbom` e `attest`, para `ghcr.io/<OWNER>/homelab-k8s/postgres` (contexto `images/postgres`): só na `main`, mesmas permissões, mesmo BuildKit, sem cache do Actions, scan do digest publicado e atestado de proveniência e de SBOM com a identidade de `ci.yml@refs/heads/main`. O SBOM viaja no artefato `postgres-sbom` |
| `rescan` (workflow separado) | Sob demanda e pelo cron de segunda-feira às 10h UTC, que roda pela primeira vez em 21/12/2026 (até 20/12 só houve execuções de PR e manuais): Trivy em cada imagem que o overlay do prod fixa. Achado HIGH ou CRITICAL com correção falha o job se a imagem for deste repositório; numa imagem de terceiros, vira aviso para trocar o digest quando o upstream reconstruir. Na primeira rodada local, a API saiu limpa e o `postgres:18.7` oficial teve 12 HIGH corrigidos no Debian (glibc, OpenSSL, zstd) em 15/12/2026, e 14 em 20/12/2026 (Trivy 0.77.0). Com o Postgres construído aqui, o job falha por ele também ([ADR 0016](docs/adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)) |

Os binários baixados no CI (k3d, k6 e kubeconform) e o CRD do `ServiceMonitor` usado no e2e são conferidos por sha256.

## O que mudou em relação ao Swarm

| Docker Swarm (devops-api-flask) | Kubernetes (aqui) |
| --- | --- |
| `service` com `replicas` | `Deployment` + `Service`; HPA no prod |
| `deploy.labels` do Traefik | `Ingress` com `ingressClassName: traefik` |
| *Overlay network* compartilhada | DNS de `Service` e NetworkPolicies com bloqueio de entrada e saída por padrão |
| `healthcheck` | `livenessProbe` em `/health` e `readinessProbe` em `/ready` |
| Docker secrets | `Secret` gravado pelo Terraform com senha gerada no apply |
| `docker stack deploy` por SSH | `kubectl apply -k` por ambiente |
| Tarefas em memória | Postgres com volume persistente |
| Tag `latest` | Tag pelo SHA do commit |
| `tasks.<serviço>` no `dns_sd_configs` | `ServiceMonitor` |
| Promtail | Grafana Alloy |

## Consumo medido

Medido em 20/12/2026 (21:00 UTC) com todos os add-ons, dev e prod rodando, cluster ocioso, no Docker Desktop (WSL2, 8 vCPUs e 16 GB para o Docker). O prod estava com 2 réplicas da API. Não inclui a memória da própria VM do WSL2.

`docker stats --no-stream`, por container do k3d (cerca de 5,2 GiB no total):

| Container k3d | Memória |
| --- | --- |
| server-0 (control plane) | 2,88 GiB |
| agent-0 | 1,15 GiB |
| agent-1 | 1,18 GiB |
| load balancer | 26 MiB |

`kubectl top pods -A`, soma dos pods por namespace (2.761 MiB no total, segunda leitura 40 s depois da primeira):

| Namespace | Memória | Maiores |
| --- | --- | --- |
| monitoring | 1.703 MiB | Prometheus 727, Grafana 626, Alloy 113, Loki 104 |
| argocd | 277 MiB | application-controller 147, repo-server 62, server 58 |
| cosign-system | 204 MiB | 2 réplicas do webhook, ~102 cada |
| kube-system | 179 MiB | Traefik 80, metrics-server 40, CoreDNS 37 |
| tasks-prod | 135 MiB | 2 réplicas da API (51 cada) e Postgres (33) |
| cert-manager | 121 MiB | cainjector 54 |
| tasks-dev | 88 MiB | API (53) e Postgres (35) |
| node-exporter | 54 MiB | 3 pods do DaemonSet, de 17 a 19 cada |

A diferença entre os containers e os pods é do próprio K3s (API server, etcd/kine, kubelet) e do cache de páginas. Os pods do Argo CD somaram cerca de 200 MiB logo depois de subir, em 14/12; em 20/12, ociosos, somavam 277 MiB. O chart não define limite de memória para nenhum deles.

## Rollout sob carga

`loadtest/rollout.js`: k6 rodando nativo no host (fora do Docker), 50 req/s constantes em `GET /tasks` por 75 s, com um `kubectl rollout restart` no meio de cada rodada, 1 réplica no dev.

| Configuração da API | Rodadas | Requisições | Respostas fora de 2xx |
| --- | --- | --- | --- |
| Sem `preStop` | 3 | 11.252 | 989 (53, 458 e 478) |
| `preStop` de 10 s, `terminationGracePeriodSeconds: 40` e `--keep-alive 95` no gunicorn | 3 | 11.252 | 0 |

O k6 não descartou nenhuma iteração em nenhuma rodada. As rodadas foram registradas em 07/12/2026, e a saída bruta do k6 não está no repositório. O SHA da imagem não ficou no histórico: a configuração sem `preStop` é a anterior ao commit `963cd8c` e a com `preStop` é a posterior.

O total de 11.252 é o mesmo nas duas configurações e fica 2 acima de 3 × 50 × 75 = 11.250. O `loadtest/rollout.js` usa o executor `constant-arrival-rate`, que conta iterações, e em 20/12/2026 três rodadas de 75 s dele contra o dev, sem restart, deram 3.751 requisições cada, ou seja, `taxa × duração + 1`. Três rodadas assim somam 11.253, uma a mais que os 11.252 registrados. Essa diferença de 1 não foi isolada: sem a saída bruta de 07/12, não há como saber qual rodada teve 3.750.

As rodadas desta seção e da seguinte foram por HTTP na porta 8080, antes do TLS. Hoje os scripts vão por padrão para `https://<host>:8443`, com o host apontado para `127.0.0.1` pelo próprio k6 e sem verificar o certificado da CA local; `BASE` e `HOST` mudam o destino. Conferido com 10 s de cada um: `rollout.js` no dev, 500 de 500 respostas 2xx; `hpa.js` no prod, 3.301 requisições, nenhuma fora de 2xx.

## HPA sob carga

`loadtest/hpa.js`: k6 nativo no host, 30 s de aquecimento a 10 req/s e depois 300 req/s constantes em `GET /tasks` por 180 s, no prod (HPA de 2 a 4 réplicas). Os limites do script reprovam a rodada com p99 acima de 300 ms ou mais de 0,5% de falhas na fase de carga, ou com qualquer iteração descartada na rodada inteira, quando o k6 não consegue manter a taxa. O limite das iterações descartadas entrou depois das rodadas desta seção, e as tabelas trazem todas elas, inclusive as que algum limite reprova. Cada rodada começou com o HPA de volta em 2 réplicas. Foram três rodadas com o liveness atual e três com o anterior, aplicado com `kubectl patch` e revertido no fim.

| Liveness | Rodada | Requisições | Fora de 2xx | Iterações descartadas | p95 / p99 no k6 | p95 no servidor | Restarts |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Atual: timeout 5 s, 6 falhas | 1 | 54.001 | 0 | 0 | 54 ms / 147 ms | 7 ms | 0 |
| | 2 | 53.052 | 0 | 949 | 1,9 s / 3,2 s | 32 ms | 0 |
| | 3 | 54.001 | 0 | 0 | 31 ms / 84 ms | 8 ms | 0 |
| Anterior: timeout 2 s, 3 falhas | 1 | 53.662 | 0 | 339 | 452 ms / 895 ms | 33 ms | 0 |
| | 2 | 47.950 | 12.951 (27%) | 6.050 | 10,5 s / 11,5 s | 183 ms | 6 |
| | 3 | 53.904 | 0 | 96 | 228 ms / 566 ms | 20 ms | 0 |

O HPA chegou a 4 réplicas, o máximo, em todas as rodadas. O p95 no servidor vem do histograma do Flask no Prometheus e mede só o tempo dentro da aplicação; o restante da latência vista pelo k6 passa fora do Flask, no próprio k6, na rede, no Traefik ou na fila do gunicorn.

O k6 e o cluster dividem o mesmo notebook, e por isso as rodadas variam. Na rodada 2 do liveness atual, a mesma carga gastou cerca de 50% mais CPU por réplica que nas outras duas, e a latência subiu sem nenhuma falha. Com o liveness anterior, a saturação virou restart: na rodada 2, o kubelet matou pods que só estavam lentos, a capacidade caiu no pico e 27% das requisições falharam. Três rodadas por configuração mostram que esse restart acontece, mas não com que frequência. A rodada 2 do liveness atual também ficou acima do limite de latência do k6 (`p(99)<300`) e descartou 949 iterações: sem restart, mas fora do SLO de latência.

### Cinco rodadas com o liveness atual

Em 14/12/2026, por HTTPS na 8443, com o mesmo `hpa.js` e as NetworkPolicies de saída da plataforma já aplicadas. Cada rodada começou 30 s depois de o HPA voltar a 2 réplicas prontas. Os números são da fase de carga, sem o aquecimento, menos as iterações descartadas, que contam a rodada inteira.

| Rodada | Requisições | Erros no k6 | Iterações descartadas | Mediana | p95 | p99 | Réplicas | Restarts |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 53.826 | 0 | 175 | 12 ms | 322 ms | 794 ms | 4 | 0 |
| 2 | 54.000 | 0 | 0 | 6 ms | 34 ms | 112 ms | 4 | 0 |
| 3 | 51.448 | 70 | 2.552 | 11 ms | 4,8 s | 7,7 s | 4 | 0 |
| 4 | 53.948 | 0 | 53 | 11 ms | 127 ms | 351 ms | 4 | 0 |
| 5 | 54.001 | 0 | 0 | 6 ms | 33 ms | 62 ms | 4 | 0 |
| Mediana (mín. a máx.) | 53.948 (51.448 a 54.001) | 0 (0 a 70) | 53 (0 a 2.552) | 11 ms (6 a 12) | 127 ms (33 ms a 4,8 s) | 351 ms (62 ms a 7,7 s) | 4 | 0 |

Os 70 erros da rodada 3 foram 41 timeouts de 10 s do k6 e 29 conexões fechadas (EOF). No Traefik, nenhuma rodada teve resposta 5xx; na rodada 3 apareceu a série do código 499, de cliente que desistiu. A razão de requisições acima de 300 ms gravada pelas regras chegou a 14,45% nas janelas de 5 min a 2 h às 19:03:30 UTC, no começo da rodada 1, quando elas só tinham o tráfego dela, e caiu para 9,64% na avaliação seguinte. O `BurnFast` pede as janelas de 1 h e de 5 min acima de 14,4% por 2 min e não disparou; na outra dupla dele, a janela de 6 h estava em 2,15%, abaixo dos 6%. Na rodada 3, a de 1 h chegou a 8,65%, às 19:24 UTC. O `TasksApiLatencyBudgetBurnSlow` disparou às 19:38:30 UTC e chegou ao sink. Com as regras de hoje, que tiram o 499 da latência, a razão no momento do disparo fica igual (3,8% em 1 d e 5,9% em 2 h): a série do 499 nasceu durante a rodada, e o `rate` não conta o primeiro valor de uma série. Foi queima planejada, como prevê a [ADR 0013](docs/adr/0013-politica-de-orcamento-de-erro.md).

Nada mudou na configuração entre as rodadas, e o p99 do k6 passou de 300 ms em três das cinco. A rodada única de 299 ms citada nos SLOs não bastava para dizer se 300 req/s cabem na meta de latência neste notebook: a mediana de cinco é 351 ms, com faixa de 62 ms a 7,7 s.

### Cinco rodadas com 4 réplicas desde o início

Nas cinco rodadas acima, o maior p99 em janelas de 1 min foi de 241 ms dentro da aplicação e de 5 s no Traefik, o maior bucket do histograma, os dois na rodada 3. As réplicas 3 e 4 ficaram prontas de 36 a 91 s depois do degrau para 300 req/s, que começa 30 s depois do início do k6, pelos horários de criação e de prontidão dos pods no kube-state-metrics. Para separar essa subida do resto, as cinco rodadas foram repetidas com o HPA do prod em `minReplicas: 4`, aplicado com `kubectl patch` às 20:50:56 UTC de 14/12/2026 e revertido às 00:30:29 UTC de 15/12. Foi uma janela de teste planejada, como prevê a [ADR 0013](docs/adr/0013-politica-de-orcamento-de-erro.md): o Application ficou `OutOfSync`, e o `ArgoAppOutOfSync` disparou às 21:52 e resolveu às 00:32.

| Rodada | Requisições | Erros no k6 | Iterações descartadas | Mediana | p95 | p99 | Réplicas | Restarts |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 53.809 | 0 | 191 | 9 ms | 242 ms | 615 ms | 4 | 0 |
| 2 | 53.964 | 0 | 36 | 7 ms | 57 ms | 234 ms | 4 | 0 |
| 3 | 54.000 | 0 | 0 | 7 ms | 50 ms | 115 ms | 4 | 0 |
| 4 | 53.974 | 0 | 26 | 8 ms | 98 ms | 247 ms | 4 | 0 |
| 5 | 54.001 | 0 | 0 | 6 ms | 24 ms | 51 ms | 4 | 0 |
| Mediana (mín. a máx.) | 53.974 (53.809 a 54.001) | 0 | 26 (0 a 191) | 7 ms (6 a 9) | 57 ms (24 a 242 ms) | 234 ms (51 a 615 ms) | 4 | 0 |

Com as 4 réplicas prontas desde o início, o p99 do k6 passou de 300 ms em uma rodada de cinco, contra três de cinco com o HPA começando em 2 na série de cima, e a mediana caiu de 351 ms para 234 ms, sem erro nem restart. As duas séries rodaram uma depois da outra, de 14/12 a 15/12, e é só esse par que dá para comparar; as faixas se sobrepõem (51 a 615 ms contra 62 ms a 7,7 s), e cinco rodadas por série não separam as duas configurações com folga. A variação diminuiu, mas continuou: três rodadas ainda descartaram iterações (191, 36 e 26), e, na rodada 1, o p99 de 1 min no Traefik chegou a 1,1 s, enquanto o da aplicação ficou em até 135 ms e a CPU da VM do Docker Desktop, onde rodam os nós, em até 66%. Esse tempo a mais passa fora do Flask: na rede até o pod, na fila do gunicorn ou no próprio Traefik.

As séries com 4 réplicas e com o HPA começando em 2 medem coisas diferentes. Com 4 réplicas quentes, o resultado é o da capacidade; com o HPA começando em 2, inclui o tempo até as réplicas 3 e 4 ficarem prontas, que é a elasticidade do HPA por CPU. Só a comparação dentro do mesmo período vale: em 14/12 e 15/12, 4 réplicas ficaram dentro da meta de 300 ms em 4 de 5 rodadas, e o HPA começando em 2, em 2 de 5. Entre dias a comparação não vale. Com o HPA começando em 2 e o mesmo `hpa.js`, o p99 mediano foi de 351 ms em 14/12 para 49,1 ms em 20/12 ([abaixo](#cinco-rodadas-em-2012-com-a-verificação-de-imagem)), uma diferença maior que a de 351 para 234 ms entre as duas configurações no mesmo período. O HPA e o script não mudaram, mas a imagem da API mudou entre os dois dias (promoções de `sha-e150d38` e `sha-ac762aa` em 14/12 e de `sha-8449a52` em 19/12, com dependências novas e ajustes no gunicorn e no acesso ao banco), e o estado do host não foi controlado. Essas causas não foram separadas. Dentro de cada série, com a mesma configuração, o p99 varia de 62 ms a 7,7 s em 14/12 e de 43,2 ms a 2,17 s em 20/12, porque o k6 e o cluster dividem o notebook; esse ruído do host entre rodadas e entre dias domina a diferença entre as configurações. Os 234 ms de 14/12 com 4 réplicas e os 49,1 ms de 20/12 com o HPA começando em 2 não se comparam, e não há série de 4 réplicas em 20/12. A meta de 300 ms continua, porque o SLO mede 30 dias de tráfego e não uma rodada de 180 s; a alternativa registrada na [ADR 0004](docs/adr/0004-hpa-por-cpu-sem-limite-de-cpu.md), sem data, é escalar por requisições por pod ([ADR 0013](docs/adr/0013-politica-de-orcamento-de-erro.md)).

### Cinco rodadas em 20/12 com a verificação de imagem

Em 20/12/2026, das 12:56 às 13:39 UTC, as cinco rodadas foram repetidas no prod com o mesmo `hpa.js`, por HTTPS na 8443, com o procedimento das cinco rodadas de 14/12: o HPA começando em 2 réplicas, 2 pods prontos e mais 30 s antes de cada rodada, sem tocar no HPA nem no Deployment. O cluster era o k3d do notebook, com a verificação de imagem na admissão do `tasks-prod` (policy-controller no `cosign-system`) e nenhuma VM do VirtualBox ligada (`VBoxManage list runningvms` vazio antes de cada rodada). Os números são da fase de carga, e as iterações descartadas contam a rodada inteira. O degrau começa 30 s depois do início do k6.

| Rodada | Início (UTC) | Requisições | Falhas | Iterações descartadas | p95 | p99 | Degrau até `Ready`, réplicas 3 e 4 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 12:56:36 | 53.222 | 0 | 779 | 984 ms | 2,17 s | 58 s e 56 s |
| 2 | 13:06:24 | 54.001 | 0 | 0 | 18,4 ms | 49,1 ms | 55 s e 60 s |
| 3 | 13:16:14 | 54.001 | 0 | 0 | 19,5 ms | 52,2 ms | 50 s e 56 s |
| 4 | 13:26:04 | 54.000 | 0 | 0 | 19,8 ms | 46,6 ms | 31 s e 36 s |
| 5 | 13:35:51 | 54.000 | 0 | 0 | 16,1 ms | 43,2 ms | 45 s e 50 s |
| Mediana (mín. a máx.) | | | 0 | 0 (0 a 779) | 19,5 ms (16,1 ms a 984 ms) | 49,1 ms (43,2 ms a 2,17 s) | 31 a 60 s |

Só a rodada 1 passou de 300 ms. Nela, uma das duas réplicas novas foi para o `k3d-homelab-agent-1` e baixou a imagem (`Pulling` às 12:57:43, `Pulled` às 12:57:53); a outra e as oito das rodadas 2 a 5 rodaram no `k3d-homelab-server-0`, onde a imagem já estava. O degrau até `Ready` da rodada 1 (58 e 56 s) ficou na faixa das rodadas 2 e 3 (50 a 60 s). O p99 mediano ficou em 49,1 ms. As cinco rodadas de 14/12, com o mesmo `hpa.js` e o HPA também começando em 2, deram 351 ms, mas são de outro dia, com outra imagem da API e outro estado do host, e a diferença não foi isolada (ver [acima](#cinco-rodadas-com-4-réplicas-desde-o-início)). Nos dois dias, o tempo do degrau até `Ready` conta do começo da fase de 300 req/s, 30 s depois do início do k6: 36 a 91 s em 14/12, pelo kube-state-metrics, e 31 a 60 s em 20/12, pelos eventos do Kubernetes.

Durante a rodada 1, o `TasksApiLatencyBudgetBurnFast` (`critical`) disparou às 13:00:29 UTC e resolveu às 13:07:59 UTC (`startsAt` e `endsAt` no log do `alert-sink`); o sink recebeu o `firing` às 13:01:03 e o `resolved` às 13:11:03. Foi queima planejada, como prevê a [ADR 0013](docs/adr/0013-politica-de-orcamento-de-erro.md): teste de carga no prod, registrado aqui com o horário, sem silenciar o alerta. As rodadas 2 a 5 não geraram alerta de SLO no sink.

A validação do `policy.sigstore.dev` levou em média de 5,1 a 5,7 s por rodada, pela métrica do apiserver, nas criações de pod e nas atualizações do Deployment e do ReplicaSet, e de 2,5 a 3,1 s por imagem no log do webhook. Do `SuccessfulRescale` ao `PodScheduled` passaram 10 a 18 s, de 20% a 44% do degrau até `Ready`. As fases estão na [ADR 0004](docs/adr/0004-hpa-por-cpu-sem-limite-de-cpu.md).

## Problemas encontrados

Coisas que quebraram durante a montagem e como ficaram resolvidas:

| Sintoma | Causa | Solução |
| --- | --- | --- |
| `kubectl` sem resposta logo após criar o cluster no Windows | O kubeconfig apontava para `host.docker.internal`, que resolvia para o IP da rede local | `kubeAPI.host` e `hostIP` em `127.0.0.1`, porta fixa 6550, em `cluster/k3d.yaml` |
| `helm install` do Loki falhava com "more than zero replicas configured for both the monolithic and simple scalable targets" | O chart 21.x mantém réplicas padrão em `backend`, `read` e `write` | Zerar as três em `values/loki.yaml` |
| Painel de req/s por rota vazio | `flask_http_request_total` só tem `method` e `status`; o label de rota está no histograma | Usar `flask_http_request_duration_seconds_count` |
| Volume do Postgres 18 montado no caminho antigo | A partir do 18 o `PGDATA` é `/var/lib/postgresql/18/docker` | Montar o PVC em `/var/lib/postgresql` |
| Sob carga, pods da API reiniciavam no pico e um deles travou em `CreateContainerError` | O `/health` divide as 4 threads do gunicorn com o tráfego; com timeout de 2 s e 3 falhas, o kubelet matava pods que só estavam saturados | Liveness com `timeoutSeconds: 5` e `failureThreshold: 6`; a readiness continua tirando o pod do balanceamento |
| Traefik devolvia 502 logo depois de um rollout | O pod antigo recebia SIGTERM e fechava as conexões enquanto o Traefik ainda o tinha como destino | `preStop` com `sleep`, mais tempo de encerramento e keep-alive do gunicorn acima do pool do Traefik ([Rollout sob carga](#rollout-sob-carga)) |
| Cada `kubectl apply` do prod derrubava as réplicas de 4 para 2 | O overlay fixava `replicas: 2` e brigava com o HPA | Sem `replicas` nos manifests; o HPA decide |
| Chart do Loki desatualizado no repositório `grafana` | Desde mar/2026 o chart é mantido em `grafana-community` | Usar `https://grafana-community.github.io/helm-charts` |
| Depois de reiniciar o host ou o cluster, pods ficam parados em `CreateContainerError` com "failed to reserve container name" | No boot, o k3s agent reinicia algumas vezes (`failed to find interface with specified node ip`) enquanto o containerd segue de pé. No log do containerd, o container é criado e iniciado, e 0,5 s depois chega outro pedido com o mesmo nome; a reserva do nome não é liberada nem depois que o container é removido. Em 3 ciclos de `k3d cluster stop/start`, só um voltou sozinho (em 5 min 41 s); nos outros dois, `svclb-traefik`, Loki e Grafana continuavam presos depois de 12 min | Recriar o pod. `scripts/post-reboot.sh` lista os presos e imprime o `kubectl delete pod` de cada um; o alerta `PodStuckCreateContainerError` dispara depois de 10 min, para não pegar o ciclo que se recupera sozinho |
| Painéis de `rate()` vazios no Grafana, com o Prometheus guardando só 1 amostra a cada 5 min | O relógio do Windows estava 2 min 15 s adiantado, e a VM do WSL alternava entre essa hora e a certa. O Prometheus descartava como fora de ordem toda amostra mais antiga que a última gravada, cerca de 500 por segundo | Sincronizar o relógio do Windows. Os descartes pararam uns 2,5 min depois, quando a hora real passou das amostras gravadas adiantadas. O contador `prometheus_target_scrapes_sample_out_of_order_total` mostra o problema |
| `terraform plan` falhava com "no cached repo found" depois de limpar o `%TEMP%` | O SDK do Helm percorre o `repositories.yaml` global do usuário e exige o índice em cache de cada repositório listado, mesmo com `repository` por URL nos `helm_release`: com o cache global vazio, o plano do `policy-controller` falhou procurando `prometheus-community-index.yaml` | `repository_config_path` e `repository_cache` no provider `helm`, em `infra/terraform/.helm/`, ignorada pelo git. Com `HELM_REPOSITORY_CACHE` apontando para uma pasta vazia, o plano passou |

## Decisões registradas

| ADR | Decisão |
| --- | --- |
| [0001](docs/adr/0001-terraform-para-add-ons-kustomize-para-a-app.md) | Terraform para os add-ons, Kustomize para a aplicação |
| [0002](docs/adr/0002-postgres-em-statefulset-sem-operador.md) | Postgres em StatefulSet, sem operador |
| [0003](docs/adr/0003-dev-e-prod-no-mesmo-cluster.md) | Dev e prod no mesmo cluster |
| [0004](docs/adr/0004-hpa-por-cpu-sem-limite-de-cpu.md) | HPA por CPU, sem limite de CPU |
| [0005](docs/adr/0005-migrations-em-initcontainer.md) | Migrations em initContainer |
| [0006](docs/adr/0006-rate-limit-global-por-host.md) | Rate limit global por host no Traefik |
| [0007](docs/adr/0007-senhas-do-postgres-pelo-terraform-write-only.md) | Senhas do Postgres pelo Terraform em campo *write-only* |
| [0008](docs/adr/0008-argo-cd-so-no-prod-com-sync-manual.md) | Argo CD só no prod, com sync manual da `main` |
| [0009](docs/adr/0009-tls-com-ca-local-na-porta-8443.md) | TLS com CA local do cert-manager na porta 8443 |
| [0010](docs/adr/0010-verificacao-de-imagem-no-prod.md) | Verificação de proveniência da imagem no prod com o policy-controller (Postgres na 0016) |
| [0011](docs/adr/0011-backup-agendado-com-restore-verificado.md) | Backup agendado com restore verificado no próprio job |
| [0012](docs/adr/0012-copia-do-backup-fora-do-cluster-com-age.md) | Cópia do backup fora do cluster, cifrada com age, por tarefa do Windows |
| [0013](docs/adr/0013-politica-de-orcamento-de-erro.md) | Política de orçamento de erro do prod |
| [0014](docs/adr/0014-digest-do-postgres-fixado-na-politica-de-admissao.md) | Digest do Postgres fixado na política de admissão do prod (substituída pela 0016) |
| [0015](docs/adr/0015-cluster-kubeadm-em-vms.md) | Cluster kubeadm em VMs do VirtualBox |
| [0016](docs/adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md) | Imagem do Postgres construída e atestada neste repositório |

## Próximos passos

- Mandar os alertas para o celular por um receiver do Telegram no Alertmanager. Hoje todos caem num receiver de log, e o Alertmanager está sem saída para a internet desde o PR #71.
- Levar a cópia do backup e a chave do age para fora do notebook. Hoje a cópia cifrada vai para uma pasta sincronizada pelo próprio notebook, e a chave privada só existe nele ([ADR 0012](docs/adr/0012-copia-do-backup-fora-do-cluster-com-age.md)).
- Aplicar no cluster kubeadm os add-ons do Terraform e o overlay prod, que a [ADR 0015](docs/adr/0015-cluster-kubeadm-em-vms.md) deixou de fora.
- Até 29/12/2026, conferir se a chave do `pkgs.k8s.io` foi renovada com o mesmo fingerprint. Se trocar de chave, o `up.sh` falha no preparo dos nós até o fingerprint do script ser atualizado ([ADR 0015](docs/adr/0015-cluster-kubeadm-em-vms.md)).

## Licença

[MIT](./LICENSE)
