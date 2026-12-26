# Arquitetura, escolhas e limites

[Voltar ao README](../README.md)

## Escopo e limites

O projeto mostra cada capacidade uma vez, na forma que ela teria num ambiente de produção, num único notebook. Isso define alguns limites:

- Os três nós do k3d são containers no mesmo host e no mesmo disco. Uma falha do notebook derruba tudo. Com um só nó morto, o que cai depende do que estava nele: o do Traefik para o prod por cerca de 1 min e meio, o de uma das 2 réplicas da API faz de 6% a 8% das requisições falharem por cerca de 50 s, e o do Postgres para o prod até o nó voltar ou até alguém [restaurar o dump em outro nó](runbooks/backup.md#o-nó-não-volta), perdendo o que veio depois dele ([Perda de um nó](medicoes.md#perda-de-um-nó)).
- Postgres, Alertmanager, Prometheus e o Traefik (o padrão do K3s) têm uma réplica cada. O Prometheus guarda 3 dias.
- O `local-path` do K3s não impõe o tamanho do PVC: o kubelet reporta a capacidade do disco virtual do Docker (cerca de 1 TB em `kubelet_volume_stats_capacity_bytes`, nos PVCs do Postgres, do Loki e do Prometheus). Os 1, 2 e 5 GiB do diagrama são só declarativos, e o `KubePersistentVolumeFillingUp` não dispara pelo crescimento do volume. O disco virtual é maior que o do notebook, então os alertas de disco do node-exporter também não veem o disco real enchendo.
- Os alertas vão para um receiver que grava em log dentro do cluster. Ninguém recebe mensagem.
- Os Secrets do K3s são cifrados no datastore com uma chave que fica no mesmo nó. Isso protege uma cópia vazada do arquivo do datastore, não o nó.
- O repositório tem um mantenedor. Os PRs passam pelos checks obrigatórios e por commits assinados, e quem aprova o merge é o mesmo autor.

## Arquitetura

As duas imagens do [README](../README.md) mostram a arquitetura e o fluxo de entrega. Os diagramas abaixo têm mais detalhe: o primeiro segue uma requisição e a imagem até o cluster, o segundo mostra onde cada peça roda.

### Fluxo de uma requisição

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

### Onde cada peça roda

O diagrama abaixo mostra onde cada peça roda: os containers do k3d, os namespaces, os objetos de cada um, os volumes e quem cria cada parte (Terraform ou Kustomize). `tasks-dev` e `tasks-prod` saem da mesma `base`; as diferenças estão marcadas no próprio bloco.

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
        secapi["Secret postgres-api<br/>password do papel tasks_app"]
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
        probe["blackbox exporter<br/>sonda do prod"]
      end
    end
  end

  user --> lb --> traefik
  traefik -->|"Host: tasks.*"| ing --> svcapi --> dep
  traefik -->|"Host: grafana.localhost"| graf
  dep -->|"SQL :5432, papel tasks_app (migrate: tasks)"| svcpg --> pg --> pvc
  dep -.->|"DNS :53"| coredns
  cm -.-> dep
  sec -.-> dep
  secapi -.-> dep
  sec -.-> pg
  lp -.->|"provisiona"| pvc
  lp -.-> prompvc
  lp -.-> lokipvc

  sm -.->|"descoberta"| prom
  prom -->|"scrape :9100"| svcapi
  prom -->|"PodMonitor :metrics"| traefik
  prom -->|"PodMonitor /probe a cada 30 s"| probe
  probe -->|"HEAD /ready, Host: tasks.localhost"| traefik
  prom --> prompvc
  alloy -->|"lê logs dos pods"| kapi
  alloy -->|"push"| loki --> lokipvc
  graf --> prom
  graf --> loki

  ops -->|"kubectl apply -k overlays/dev"| kapi
  ops -->|"terraform: charts, Argo CD, NetworkPolicies da plataforma,<br/>Secrets do Grafana, do Argo CD e do Postgres"| kapi
  argocd -->|"prod: sync manual de overlays/prod da main"| kapi
  ops -.->|"teste antes do PR: docker build + k3d image import"| dep
  ci -->|"push na main"| ghcr
  ghcr -.->|"dev e prod: pull por tag@digest"| dep
```

| Camada | O que roda ali | Quem cria |
| --- | --- | --- |
| Host | Containers do k3d (1 server, 2 agents, load balancer); portas 8080, 8443 e 6550 só em `127.0.0.1` | `k3d cluster create --config cluster/k3d.yaml` |
| `kube-system` | Traefik, CoreDNS e o provisionador local-path, que já vêm no K3s | K3s |
| `tasks-dev` | API, Postgres com o contêiner `wal-archiver` e o PVC do arquivo de WAL, Ingress, Middleware, NetworkPolicies, ServiceMonitor | `kubectl apply -k k8s/overlays/dev` |
| `tasks-prod` | O mesmo do dev, sem o arquivamento de WAL e sem a quota, mais HPA e PDB | Namespace por `kubectl apply -f`; o resto pelo Argo CD, sync manual da `main` |
| `argocd` | Argo CD (controller, server, repo-server, redis), AppProjects e o Application `tasks-prod`; Roles do Argo no `tasks-prod` | Terraform (`argocd.tf`) |
| Secret `postgres` | Senhas dos papéis `tasks` e `postgres`, em campo *write-only* | Terraform (`app-secrets.tf`) |
| Secret `postgres-api` | Senha do papel `tasks_app`, só com DML, que a API usa; o papel vem do `scripts/app-role.sh` | Terraform (`app-secrets.tf`) |
| Secret `postgres-backup` | Senha do papel `backup`, só de leitura, que o CronJob de backup usa; o papel vem do `scripts/backup-role.sh` | Terraform (`app-secrets.tf`) |
| `monitoring` | Prometheus, Grafana, Loki, Alloy, alertas, a sonda do prod, NetworkPolicies e o dashboard | Terraform (`main.tf`, `alerting.tf` e `probe.tf`) |
| `cert-manager` | cert-manager, a CA local e os ClusterIssuers | Terraform (`tls.tf`) |
| `cosign-system` | policy-controller do Sigstore e as ClusterImagePolicies | Terraform (`policy.tf`) |
| Fora do cluster | CI no GitHub Actions e a imagem no GHCR | `.github/workflows/ci.yml` |

## Escolhas

| Componente | Escolha | Por quê |
| --- | --- | --- |
| Cluster | K3s via [k3d](https://k3d.io) (K3s em containers Docker), criado por `scripts/bootstrap.sh` com `cluster/k3d.yaml` | Sobe em cerca de um minuto e roda igual no CI. Já traz Traefik, metrics-server, local-path e controlador de NetworkPolicy |
| Ingress | Traefik embutido no K3s | Mesmo proxy da fase Swarm; as *labels* viraram objetos `Ingress` |
| Manifests | Kustomize com `base`, `overlays/dev`, `overlays/prod` e *components* de monitoramento, TLS e arquivamento de WAL | Overlays de dev e prod sem template; o `kubectl` já aplica com `-k` ([ADR 0001](adr/0001-terraform-para-add-ons-kustomize-para-a-app.md)) |
| Deploy do prod | Argo CD lendo `k8s/overlays/prod` da `main`, sync manual | O `prod-sync.sh` recusa SHA fora da `main`, que só recebe PR com `app`, `manifests`, `terraform` e `e2e` verdes; o dev segue com `kubectl apply` antes do PR ([ADR 0008](adr/0008-argo-cd-so-no-prod-com-sync-manual.md)) |
| Add-ons | Terraform com os providers `helm` e `kubernetes`, dentro do cluster que o k3d já criou | Versões de chart fixadas e `plan` antes de mudar ([ADR 0001](adr/0001-terraform-para-add-ons-kustomize-para-a-app.md)) |
| Métricas | kube-prometheus-stack | Prometheus Operator descobre a API por `ServiceMonitor` |
| Logs | Loki monolítico + Grafana Alloy | O Promtail chegou ao fim de vida em mar/2026; o Alloy lê os logs pela API do Kubernetes |
| Banco | Postgres 18 em `StatefulSet` com PVC | Resolve o estado em memória da versão Swarm ([ADR 0002](adr/0002-postgres-em-statefulset-sem-operador.md)) |
| Imagem | GHCR, tag pelo SHA do commit, com SBOM e proveniência assinada pelo CI | Rollback aponta para uma versão exata e verificável |
| Segredos | Senhas do Postgres e do Grafana geradas pelo Terraform como valor efêmero e gravadas em Secrets por campo *write-only*; Secrets cifrados no datastore do K3s | Nenhuma senha no Git nem no state do Terraform ([ADR 0007](adr/0007-senhas-do-postgres-pelo-terraform-write-only.md)) |

O Terraform não cria o cluster: ele só age dentro dele, com o provider `kubernetes` e o `helm` apontados para o contexto `k3d-homelab`. Cuida dos add-ons por Helm, dos Secrets em campo *write-only*, do Argo CD, das NetworkPolicies da plataforma, das políticas de imagem e de poucos objetos soltos, como o `alert-sink`, a sonda do prod e a `HelmChartConfig` do Traefik. Nenhum `.tf` usa `local-exec` nem provisioner, e não há bloco `backend`: o state é local e fica fora do Git. Helm instala os componentes de terceiros e os charts locais (`homelab-ca` e `image-policies`), e Kustomize cuida da aplicação, porque os overlays de dev e prod dispensam template ([ADR 0001](adr/0001-terraform-para-add-ons-kustomize-para-a-app.md)).

## Por que scripts em bash

`git ls-files '*.sh'` lista os scripts do repositório. Mais da metade fica em `tests/`, onde está o maior, o `tests/backup/run.sh`. Fora dos testes, o maior é o `cluster/kubeadm/up.sh`.

- O bash cuida da orquestração linear de um host com k3d: criar o cluster, esperar os rollouts, rodar backup e restore, disparar o sync do Argo CD (`prod-sync.sh`). Cuida também das verificações: `prod-preflight.sh`, `smoke.sh` e `slo-gate.sh`.
- O que é estado declarativo já está em Terraform (add-ons, Secrets, Argo CD) e em Kustomize (aplicação). O bash liga as duas pontas e faz o que não tem forma declarativa aqui, como o `kubectl patch` dos PVs do prod para `Retain`.
- O `shellcheck` roda no job `manifests` do CI, com `--severity=warning`, sobre todos os `.sh` versionados. O `bootstrap.sh` roda do zero, num runner vazio, no job `from-scratch` do workflow `bootstrap`.
- O `up.sh` é o ponto em que o bash pesa: ele orquestra o VirtualBox e o `cloud-init` só prepara os nós. O Ansible entra só no playbook do host, na fase do Ubuntu, como dizem os [próximos passos](#próximos-passos).

## Estrutura do repositório

```
.
├─ app/                     # API Flask, contrato OpenAPI, testes (pytest, fuzz do contrato e queda do banco) e Dockerfile multi-stage, usuário não root
├─ cluster/k3d.yaml         # Definição do cluster local
├─ cluster/kubeadm/         # Cluster kubeadm em duas VMs do VirtualBox: up.sh, down.sh, cloud-init e teste de NetworkPolicy
├─ docs/                    # Arquitetura, entrega, backup e DR, observabilidade, segurança e CI, capacidade, medições, API, bootstrap, kubeadm
├─ docs/img/                # Diagramas em PNG e as fontes para regenerar (src/)
├─ docs/adr/                # Decisões de arquitetura
├─ docs/runbooks/           # O que fazer quando cada alerta chega, como recriar o cluster com os dados e como atualizar e restaurar o kubeadm
├─ docs/postmortems/        # Incidentes medidos: linha do tempo, causa e o que mudou
├─ images/postgres/         # Dockerfile da imagem do Postgres (a oficial sem o gosu nem a chave snakeoil)
├─ infra/terraform/         # kube-prometheus-stack, Loki, Alloy, Argo CD, cert-manager, policy-controller, alertas, Secrets, NetworkPolicies da plataforma e dashboard
│  ├─ charts/               # Charts locais: CA do cert-manager (homelab-ca) e políticas de imagem (image-policies)
│  ├─ values/               # Values dos charts
│  ├─ tests/                # terraform test: validações de variáveis e invariantes de segurança, com providers simulados
│  └─ dashboards/           # Dashboard do Grafana (JSON)
├─ k8s/
│  ├─ base/                 # Deployment, Service, Ingress, StatefulSet, initdb do Postgres, CronJob de backup, NetworkPolicies
│  ├─ components/monitoring # ServiceMonitor (precisa das CRDs do Prometheus Operator)
│  ├─ components/wal-archive # Arquivamento de WAL e bases físicas do dev, para recuperação a um instante
│  ├─ components/tls        # Certificate, Ingress no websecure e redirect de HTTP (precisa do cert-manager)
│  └─ overlays/{dev,prod}   # Namespace, imagem, HPA e PDB (prod), WAL e quota (dev)
├─ loadtest/                # Scripts do k6
├─ scripts/                 # bootstrap.sh (sobe tudo do zero), smoke.sh (CRUD pelo Traefik, usado localmente e no CI), backup.sh, restore.sh, pitr-restore.sh, app-role.sh, backup-role.sh, offsite-backup.sh, verify-backup.sh, post-reboot.sh, slo-gate.sh, prod-preflight.sh, prod-sync.sh e k3s-patch.sh
├─ tests/                   # argocd-health, backup, controls, evidence, ingress, k3s-patch, kubeadm, node-loss, ops, pitr, postgres, probe, prometheus, reboot, recreate, resilience, rollback, rotation, signals e upgrade: health check em Lua do Argo CD, scripts de backup e restore, bloqueios de rede, de admissão, do banco e de leitura de Secrets, resumo do from-scratch no GitHub, conexões do load balancer, aviso de patch do K3s, upgrade e perda do etcd no cluster kubeadm, morte de um nó sob carga, scripts de pós-boot e promoção, recuperação a um instante, privilégios padrão, sonda do prod sem o Ingress, regras do Prometheus, reinício dos nós em outra ordem, recriação do cluster com os dados, upgrade e queda do banco sob carga, promoção que não fica pronta e volta à revisão anterior, rotação de senha, seletores de regras e dashboards e atualização da plataforma no lugar
└─ .github/                 # CI e Dependabot (Renovate em renovate.json)
```

## Próximos passos

- Mandar os alertas para o celular por um receiver do Telegram no Alertmanager. Hoje todos caem num receiver de log, e o Alertmanager está sem saída para a internet desde o PR #71.
- Levar a cópia do backup e a chave do age para fora do notebook. Hoje a cópia cifrada vai para uma pasta sincronizada pelo próprio notebook, e a chave privada só existe nele ([ADR 0012](adr/0012-copia-do-backup-fora-do-cluster-com-age.md)).
- Aplicar os add-ons do Terraform e o overlay prod num cluster kubeadm no host Ubuntu, que a [ADR 0015](adr/0015-cluster-kubeadm-em-vms.md) deixou de fora. Nas VMs do VirtualBox eles não entram por três motivos: o Traefik é configurado por `HelmChartConfig`, uma CRD do K3s (`infra/terraform/traefik.tf`); o `node_cidr` é a rede do k3d (`infra/terraform/variables.tf`); e cada VM tem 2,5 GiB e 1 vCPU.
- Migrar o host para Linux nativo, com Ubuntu em dual boot.
- Na fase do Ubuntu, usar Ansible só no playbook do host.
- Criar uma StorageClass com `reclaimPolicy: Retain` para o prod ao recriar o cluster no Ubuntu, no lugar do `kubectl patch` dos PVs em `scripts/bootstrap.sh`. A recriação é necessária porque o `storageClassName` do PVC e os `volumeClaimTemplates` do StatefulSet são imutáveis.
- Expor o cluster por Tailscale, numa fase própria. O Cloudflare Tunnel só entra se houver uma demo pública e um domínio.
