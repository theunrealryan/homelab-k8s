# homelab-k8s

Homelab de Kubernetes: a API de tarefas do [devops-api-flask](https://github.com/theunrealryan/devops-api-flask), que rodava em Docker Swarm, migrada para K3s com Kustomize, Terraform, Prometheus, Loki e Grafana.

O projeto anterior foi um sandbox que montei durante o estágio de DevOps na Defensoria Pública do Estado do Pará (2025) para praticar Docker Swarm, Traefik e CI/CD auto-hospedado. Este repositório é a fase seguinte, feita junto com os cursos de Kubernetes e Terraform da LINUXtips.

## Sumário

- [Arquitetura](#arquitetura)
- [Escolhas](#escolhas)
- [Estrutura](#estrutura)
- [Pré-requisitos](#pré-requisitos)
- [Subir do zero](#subir-do-zero)
- [Promover de dev para prod](#promover-de-dev-para-prod)
- [Observabilidade](#observabilidade)
- [CI](#ci)
- [O que mudou em relação ao Swarm](#o-que-mudou-em-relação-ao-swarm)
- [Consumo medido](#consumo-medido)
- [Teste de carga do HPA](#teste-de-carga-do-hpa)
- [Problemas encontrados](#problemas-encontrados)
- [Próximos passos](#próximos-passos)

## Arquitetura

```mermaid
flowchart LR
  U[curl / navegador] -->|:8080| LB[k3d load balancer]
  LB --> T[Traefik]

  subgraph cluster[K3s: 1 server + 2 agents]
    T -->|tasks.dev.localhost| ADEV[tasks-api]
    T -->|tasks.localhost| APROD[tasks-api x2..4]
    T -->|grafana.localhost| G[Grafana]

    subgraph dev[tasks-dev]
      ADEV --> PDEV[(Postgres)]
    end

    subgraph prod[tasks-prod]
      APROD --> PPROD[(Postgres)]
    end

    subgraph monitoring[monitoring]
      P[Prometheus] -->|ServiceMonitor| ADEV
      P -->|ServiceMonitor| APROD
      AL[Alloy] -->|logs dos pods| L[Loki]
      G --> P
      G --> L
    end
  end

  GH[GitHub Actions] -->|imagem por SHA| GHCR[(GHCR)]
  GHCR -.->|pull| APROD
```

## Escolhas

| Componente | Escolha | Por quê |
| --- | --- | --- |
| Cluster | K3s via [k3d](https://k3d.io) (K3s em containers Docker) | Sobe em cerca de um minuto, recria sem custo e roda igual no CI. Já traz Traefik, metrics-server, local-path e controlador de NetworkPolicy |
| Ingress | Traefik embutido no K3s | Mesmo proxy da fase Swarm; as *labels* viraram objetos `Ingress` |
| Manifests | Kustomize com `base`, `overlays/dev`, `overlays/prod` e um *component* de monitoramento | Sem template engine; o `kubectl` já aplica com `-k` |
| Add-ons | Terraform com os providers `helm` e `kubernetes` | Versões de chart fixadas, estado do que foi instalado e `plan` antes de mudar |
| Métricas | kube-prometheus-stack | Prometheus Operator descobre a API por `ServiceMonitor` |
| Logs | Loki monolítico + Grafana Alloy | O Promtail chegou ao fim de vida em mar/2026; o Alloy lê os logs pela API do Kubernetes |
| Banco | Postgres 18 em `StatefulSet` com PVC | Resolve o estado em memória da versão Swarm |
| Imagem | GHCR, tag pelo SHA do commit | Rollback aponta para uma versão exata |
| Segredos | `secretGenerator` lendo `postgres.env`, que fica fora do Git | Nenhuma senha versionada; a senha do Grafana é gerada pelo Terraform |

## Estrutura

```
.
├─ app/                     # API Flask + testes (pytest) + Dockerfile multi-stage, usuário não root
├─ cluster/k3d.yaml         # Definição do cluster local
├─ infra/terraform/         # kube-prometheus-stack, Loki, Alloy e dashboard da API
│  ├─ values/               # Values dos charts
│  └─ dashboards/           # Dashboard do Grafana (JSON)
├─ k8s/
│  ├─ base/                 # Deployment, Service, Ingress, StatefulSet, NetworkPolicies
│  ├─ components/monitoring # ServiceMonitor (precisa das CRDs do Prometheus Operator)
│  └─ overlays/{dev,prod}   # Namespace, segredo, imagem, réplicas, HPA e PDB (prod)
├─ scripts/smoke.sh         # CRUD pelo Traefik, usado localmente e no CI
└─ .github/workflows/ci.yml
```

## A API

| Método | Rota | Resposta |
| --- | --- | --- |
| `GET` | `/tasks` | Lista de tarefas |
| `POST` | `/tasks` | Cria; corpo `{"title": "..."}` com 1 a 200 caracteres |
| `PUT` | `/tasks/<id>` | Atualiza `title` e/ou `done` (booleano) |
| `DELETE` | `/tasks/<id>` | Remove |
| `GET` | `/health` | *Liveness*: só confirma que o processo responde, sem tocar no banco |
| `GET` | `/ready` | *Readiness*: testa o Postgres e cria a tabela na primeira chamada |
| `GET` | `/metrics` | Métricas Prometheus |

O contrato das rotas `/tasks` é o mesmo da versão Swarm. A criação da tabela usa `pg_advisory_xact_lock`, então réplicas subindo juntas não disputam o `CREATE TABLE`.

## Pré-requisitos

| Ferramenta | Versão usada |
| --- | --- |
| Docker (Desktop ou Engine) | 29.1 |
| k3d | 5.9.0 |
| kubectl | 1.34 (com Kustomize embutido) |
| Terraform | 1.17 |
| Helm | 4.3 (opcional, só para inspecionar charts) |
| curl e jq | para o `smoke.sh` |

No Windows os comandos abaixo rodam no Git Bash. Para memória, veja [Consumo medido](#consumo-medido).

## Subir do zero

```bash
k3d cluster create --config cluster/k3d.yaml

cd infra/terraform
terraform init
terraform plan -out=tfplan
terraform apply tfplan
cd ../..

docker build -t tasks-api:dev app
k3d image import tasks-api:dev -c homelab

printf 'password=%s\n' "$(openssl rand -hex 16)" > k8s/overlays/dev/postgres.env
kubectl apply -k k8s/overlays/dev --context k3d-homelab
kubectl -n tasks-dev rollout status deployment/tasks-api --context k3d-homelab

bash scripts/smoke.sh http://127.0.0.1:8080 tasks.dev.localhost
```

O Terraform vem antes da aplicação porque o overlay inclui um `ServiceMonitor`, que depende das CRDs do Prometheus Operator.

Os hosts `*.localhost` resolvem para `127.0.0.1` em navegadores e no curl. Se algum cliente não resolver, mande o host no cabeçalho: `curl -H 'Host: tasks.dev.localhost' http://127.0.0.1:8080/tasks`.

Para destruir tudo:

```bash
k3d cluster delete homelab
rm -f infra/terraform/terraform.tfstate*
```

## Promover de dev para prod

Os dois ambientes vivem no mesmo cluster, em namespaces separados, e a mudança sempre passa pelo `dev` primeiro:

1. Aplicar e validar no `tasks-dev` (`smoke.sh` e o dashboard).
2. Abrir PR. O CI roda testes com Postgres real, valida os manifests, sobe um K3s descartável e faz o smoke test.
3. Depois do merge, o CI publica a imagem `ghcr.io/<OWNER>/homelab-k8s/tasks-api:sha-<SHA>`.
4. Atualizar `newTag` em `k8s/overlays/prod/kustomization.yaml` para esse SHA, em outro PR.
5. Aplicar o prod:

```bash
printf 'password=%s\n' "$(openssl rand -hex 16)" > k8s/overlays/prod/postgres.env
kubectl apply -k k8s/overlays/prod --context k3d-homelab
kubectl -n tasks-prod rollout status deployment/tasks-api --context k3d-homelab
bash scripts/smoke.sh http://127.0.0.1:8080 tasks.localhost
```

O prod roda com 2 réplicas, HPA de 2 a 4 por CPU, `PodDisruptionBudget` e mais memória. Para voltar uma versão: `kubectl -n tasks-prod rollout undo deployment/tasks-api`.

## Observabilidade

| O quê | Onde |
| --- | --- |
| Grafana | http://grafana.localhost:8080, usuário `admin`, senha em `terraform -chdir=infra/terraform output -raw grafana_admin_password` |
| Dashboard da API | Grafana, "Tasks API": req/s por rota, % de 5xx, latência p95, pods prontos e logs, com seletor de ambiente |
| Métricas da API | `prometheus-flask-exporter`, agrupadas por rota (`url_rule`) para não criar uma série por id |
| Logs | Alloy lê os logs de todos os pods pela API do Kubernetes e envia ao Loki com os labels `namespace`, `pod`, `container` e `app` |

Consultas úteis no Explore:

```promql
sum by (url_rule, method) (rate(flask_http_request_duration_seconds_count{namespace="tasks-dev"}[5m]))
```

```logql
{namespace="tasks-dev", app="tasks-api"} |= "POST /tasks"
```

## CI

`.github/workflows/ci.yml`, em todo PR e push na `main`:

| Job | O que faz |
| --- | --- |
| `app` | pytest com Postgres 18 como *service container*; falha abaixo de 90% de cobertura |
| `manifests` | Renderiza os dois overlays e valida com kubeconform (inclui o schema do `ServiceMonitor`) |
| `terraform` | `fmt -check`, `init -backend=false` e `validate` |
| `e2e` | Cria o cluster com o mesmo `cluster/k3d.yaml`, importa a imagem, aplica o overlay dev e roda o `smoke.sh` pelo Traefik |
| `image` | Só na `main`: publica a imagem no GHCR com a tag `sha-<SHA>` |

## O que mudou em relação ao Swarm

| Docker Swarm (devops-api-flask) | Kubernetes (aqui) |
| --- | --- |
| `service` com `replicas` | `Deployment` + `Service`; HPA no prod |
| `deploy.labels` do Traefik | `Ingress` com `ingressClassName: traefik` |
| *Overlay network* compartilhada | DNS de `Service` e NetworkPolicies com *default deny* |
| `healthcheck` | `livenessProbe` em `/health` e `readinessProbe` em `/ready` |
| Docker secrets | `Secret` gerado pelo Kustomize a partir de arquivo fora do Git |
| `docker stack deploy` por SSH | `kubectl apply -k` por ambiente |
| Tarefas em memória | Postgres com volume persistente |
| Tag `latest` | Tag pelo SHA do commit |
| `tasks.<serviço>` no `dns_sd_configs` | `ServiceMonitor` |
| Promtail | Grafana Alloy |

## Consumo medido

Cluster deste repositório com a stack de observabilidade e o ambiente dev rodando, ocioso, no Docker Desktop (WSL2, 8 vCPUs e 16 GB para o Docker):

| Container k3d | Memória |
| --- | --- |
| server-0 (control plane) | 1,4 GiB |
| agent-0 | 950 MiB |
| agent-1 | 650 MiB |
| load balancer | 10 MiB |

Por pod, os maiores são Grafana (440 MiB), Prometheus (370 MiB) e Loki (140 MiB); API e Postgres ficam abaixo de 60 MiB cada.

## Teste de carga do HPA

k6 a 300 req/s por 150 s em `GET /tasks` no prod (`tasks.localhost`), começando com 2 réplicas. O k6 roda na mesma máquina do cluster e disputa CPU com ele, então os números valem para comparar configurações, não como capacidade absoluta.

| Liveness da API | Req/s entregues | p95 | Erros | Restarts no pico |
| --- | --- | --- | --- | --- |
| timeout 2 s, 3 falhas | 200 | 3,51 s | 6,08% | 2, mais um pod em `CreateContainerError` |
| timeout 5 s, 6 falhas | 275 | 1,70 s | 0% | 0 |

Nos dois casos o HPA levou a API de 2 para 4 réplicas, o máximo configurado. Com 4 réplicas de um processo gunicorn cada, a API é o gargalo antes do Postgres.

## Problemas encontrados

Coisas que quebraram durante a montagem e como ficaram resolvidas:

| Sintoma | Causa | Solução |
| --- | --- | --- |
| `kubectl` sem resposta logo após criar o cluster no Windows | O kubeconfig apontava para `host.docker.internal`, que resolvia para o IP da rede local | `kubeAPI.host` e `hostIP` em `127.0.0.1`, porta fixa 6550, em `cluster/k3d.yaml` |
| `helm install` do Loki falhava com "more than zero replicas configured for both the monolithic and simple scalable targets" | O chart 21.x mantém réplicas padrão em `backend`, `read` e `write` | Zerar as três em `values/loki.yaml` |
| Painel de req/s por rota vazio | `flask_http_request_total` só tem `method` e `status`; o label de rota está no histograma | Usar `flask_http_request_duration_seconds_count` |
| Volume do Postgres 18 montado no caminho antigo | A partir do 18 o `PGDATA` é `/var/lib/postgresql/18/docker` | Montar o PVC em `/var/lib/postgresql` |
| Sob carga, pods da API reiniciavam no pico e um deles travou em `CreateContainerError` | O `/health` divide as 4 threads do gunicorn com o tráfego; com timeout de 2 s e 3 falhas, o kubelet matava pods que só estavam saturados, e a recriação disputava CPU no nó | Liveness com `timeoutSeconds: 5` e `failureThreshold: 6`; a readiness continua tirando o pod do balanceamento rápido |
| Chart do Loki desatualizado no repositório `grafana` | Desde mar/2026 o chart é mantido em `grafana-community` | Usar `https://grafana-community.github.io/helm-charts` |

## Próximos passos

- GitOps com Argo CD no lugar do `kubectl apply` manual.
- Segredos cifrados no Git (SOPS ou Sealed Secrets).
- TLS com cert-manager.
- Varredura de imagem e de IaC no CI (Trivy, Checkov).
- Um cluster instalado com kubeadm, para praticar o *bootstrap* do control plane.

## Licença

[MIT](./LICENSE)
