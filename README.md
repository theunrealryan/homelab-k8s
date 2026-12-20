# homelab-k8s

[![ci](https://github.com/theunrealryan/homelab-k8s/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/theunrealryan/homelab-k8s/actions/workflows/ci.yml)

Homelab pessoal de Kubernetes: a API de tarefas do [devops-api-flask](https://github.com/theunrealryan/devops-api-flask), que rodava em Docker Swarm, migrada para K3s com Kustomize, Terraform, Prometheus, Loki e Grafana.

O devops-api-flask foi o sandbox que montei durante o estágio de DevOps na Defensoria Pública do Estado do Pará (jun a nov/2025). Este repositório é a continuação pessoal dele.

## Destaques

| O quê | Resultado medido | Onde |
| --- | --- | --- |
| Rollout sem erro sob carga | Sem `preStop`, 989 de 11.252 requisições falharam em três rodadas de `rollout restart`; com `preStop` e keep-alive do gunicorn ajustado, 0 | [Rollout sob carga](docs/medicoes.md#rollout-sob-carga) |
| Liveness que não mata pod saturado | A 300 req/s, com o liveness anterior, uma de três rodadas teve 6 restarts e 27% das respostas fora de 2xx; com timeout e limite de falhas maiores, nenhum restart em 13 rodadas com o HPA começando em 2 réplicas nem em 5 com 4 réplicas desde o início, e só uma rodada com erro (70 de 51.448 requisições, todos timeout ou conexão fechada, nenhum 5xx) | [HPA sob carga](docs/medicoes.md#hpa-sob-carga) |
| Recuperação do cluster do zero | Um segundo cluster, criado do zero ao lado do principal, ficou com o backup restaurado e verificado em 552 s; o ensaio achou três problemas de ordem, corrigidos e testados no CI | [Ensaio de recuperação do zero](docs/backup-dr.md#ensaio-de-recuperação-do-zero) |
| Só imagem do CI no prod | O policy-controller nega no `tasks-prod` imagem da API sem a atestação de proveniência do CI; uma imagem sem atestação e o busybox foram negados | [Verificação de imagem](docs/entrega.md#verificação-de-imagem) |
| Backup que se prova | O job restaura o próprio dump numa instância efêmera e compara a contagem com a origem antes de manter o arquivo; uma cópia cifrada com age sai do cluster todo dia, quando o host está ligado, com o usuário logado e o Docker de pé | [Backup e restore](docs/backup-dr.md#backup-e-restore) |
| SLOs com burn rate | Disponibilidade e latência do prod medidas no Traefik, alertas de várias janelas testados com `promtool` e com uma queda real | [SLOs](docs/observabilidade.md#slos) |

## Escopo

O projeto mostra cada capacidade uma vez, na forma que ela teria num ambiente de produção, num único notebook. Isso define alguns limites:

- Os três nós do k3d são containers no mesmo host e no mesmo disco. Topology spread, PDB e réplicas mostram a configuração; uma falha do notebook derruba tudo.
- Postgres, Alertmanager, Prometheus e o Traefik (o padrão do K3s) têm uma réplica cada. O Prometheus guarda 3 dias.
- O `local-path` do K3s não impõe o tamanho do PVC: o kubelet reporta a capacidade do disco do host (cerca de 1 TB em `kubelet_volume_stats_capacity_bytes`, nos PVCs do Postgres, do Loki e do Prometheus). Os 1, 2 e 5 GiB do diagrama são só declarativos, e o `KubePersistentVolumeFillingUp` não dispara pelo crescimento do volume.
- Os alertas vão para um receiver que grava em log dentro do cluster. Ninguém recebe mensagem.
- Os Secrets do K3s são cifrados no datastore com uma chave que fica no mesmo nó. Isso protege uma cópia vazada do arquivo do datastore, não o nó.
- O repositório tem um mantenedor. Os PRs passam pelos checks obrigatórios e por commits assinados, e quem aprova o merge é o mesmo autor.

## Documentação

- [Entrega: promoção, Argo CD, TLS e verificação de imagem](docs/entrega.md): [Promover de dev para prod](docs/entrega.md#promover-de-dev-para-prod), [Argo CD](docs/entrega.md#argo-cd), [TLS](docs/entrega.md#tls), [Verificação de imagem](docs/entrega.md#verificação-de-imagem)
- [Backup, restore e recuperação do zero](docs/backup-dr.md): [Ensaio de recuperação do zero](docs/backup-dr.md#ensaio-de-recuperação-do-zero), [Backup e restore](docs/backup-dr.md#backup-e-restore), [Senhas do Postgres](docs/backup-dr.md#senhas-do-postgres)
- [Observabilidade, SLOs e alertas](docs/observabilidade.md): [Observabilidade](docs/observabilidade.md#observabilidade)
- [Segurança e CI](docs/seguranca.md): [Segurança](docs/seguranca.md#segurança), [CI](docs/seguranca.md#ci)
- [Medições e histórico](docs/medicoes.md): [Consumo medido](docs/medicoes.md#consumo-medido), [Rollout sob carga](docs/medicoes.md#rollout-sob-carga), [HPA sob carga](docs/medicoes.md#hpa-sob-carga), [O que mudou em relação ao Swarm](docs/medicoes.md#o-que-mudou-em-relação-ao-swarm), [Problemas encontrados](docs/medicoes.md#problemas-encontrados)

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
├─ docs/                    # Entrega, backup e DR, observabilidade, segurança e CI, medições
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

O cluster usa as portas 8080, 8443 e 6550 do `127.0.0.1` e cerca de 5 GiB de memória (ver [Consumo medido](docs/medicoes.md#consumo-medido)). O Terraform baixa os charts da internet. No Windows os comandos abaixo rodam no Git Bash.

## Subir do zero

```bash
bash scripts/bootstrap.sh
```

O script faz, em ordem: cria o cluster com `cluster/k3d.yaml`, aplica os namespaces `tasks-dev` e `tasks-prod`, roda `terraform init`, `plan` e `apply`, roda o `plan` de novo com `-detailed-exitcode` para provar que o Terraform é idempotente, aplica o overlay dev (que puxa do GHCR a mesma imagem fixada no prod), cria o papel de backup, roda o smoke do dev em HTTPS, grava 3 tarefas no dev, roda um job a partir do CronJob de backup (que restaura o próprio dump e confere a contagem), tira um dump com o `backup.sh`, apaga as tarefas, restaura com o `restore.sh`, confere que a contagem voltou e roda o smoke de novo, confere com o `prod-preflight.sh` que a política de admissão aceita o Postgres da revisão e que o atestado dele passa no `gh attestation verify`, sincroniza o prod pelo Argo CD no SHA de `origin/main` (ou `SYNC_REVISION`), espera o sync terminar, cria o papel de backup do prod, roda um job de backup do prod, muda os PVs do `data-postgres-0` e do `postgres-backups` para `reclaimPolicy: Retain` (a `local-path` os cria com `Delete`), roda o `prod-preflight.sh` de novo exigindo que esses dois sejam os únicos PVs do `tasks-prod` e que ambos estejam com `Retain`, e roda o smoke do prod. O certificado da CA usado pelo smoke fica num diretório temporário.

O workflow `bootstrap` roda esse script num runner vazio do GitHub em todo PR, sob demanda e pelo cron `0 9 * * 1` (segunda-feira, 09h UTC). O cron entrou na `main` em 14/12/2026, depois das 09h UTC dessa segunda, então a primeira execução agendada é a de 21/12/2026: até 20/12/2026 (20:55 UTC), as 83 execuções do workflow vieram todas de PR. Em PR, o job `changes` só libera o job pesado `from-scratch` quando o PR muda `cluster/k3d.yaml`, `infra/terraform/`, `k8s/`, `scripts/` ou o próprio workflow; a execução agendada e a manual rodam sempre. O `from-scratch` ainda não está nas regras da `main`, então não bloqueia o merge; passa a bloquear quando entrar. Na primeira execução, o script terminou em 232 s: 31 s para o cluster, 123 s de Terraform (33 recursos), 37 s do dev e 41 s do sync e do smoke do prod.

Os namespaces da aplicação vêm antes do Terraform porque ele grava o Secret `postgres` dentro deles e cria as Roles do Argo CD no `tasks-prod`. O Terraform também instala o Argo CD com o Application `tasks-prod`, sem sync automático: o prod só sobe no primeiro sync (ver [Argo CD](docs/entrega.md#argo-cd)). O Terraform vem antes do overlay porque o overlay inclui um `ServiceMonitor`, que depende das CRDs do Prometheus Operator.

Os hosts `*.localhost` resolvem para `127.0.0.1` em navegadores e no curl. O `smoke.sh` não depende disso: com o certificado da CA ele usa `--resolve`, e sem ele manda o host no cabeçalho `Host`.

Para destruir tudo:

```bash
k3d cluster delete homelab
rm -f infra/terraform/terraform.tfstate*
certutil -user -delstore Root "homelab local CA"
```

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
