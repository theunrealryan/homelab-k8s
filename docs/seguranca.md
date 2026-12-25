# Segurança e CI

[Voltar ao README](../README.md)

## Segurança

| Camada | Controle |
| --- | --- |
| Rede do host | O load balancer do k3d e a API do Kubernetes escutam só em `127.0.0.1` |
| Transporte | HTTPS na API com certificado de 90 dias de uma CA local restrita a `localhost` e `127.0.0.0/8`; HTTP redireciona para HTTPS ([TLS](entrega.md#tls)) |
| Pods | Pod Security Standard `restricted` nos dois namespaces da aplicação; containers sem root, sem capabilities, com `seccomp` `RuntimeDefault` e sistema de arquivos raiz somente leitura (API e Postgres); sem token de ServiceAccount montado |
| Pods da plataforma | `enforce` do Pod Security por namespace, no Terraform: `restricted` em `argocd`, `cert-manager`, `cosign-system` e `monitoring`, e `privileged` só em `node-exporter`. O chart do policy-controller 0.10.8 não define `runAsNonRoot` nem `seccomp` por padrão, então os values preenchem os dois. [Detalhes](#pods-da-plataforma) |
| Rede do cluster | Entrada e saída bloqueadas por padrão nos namespaces da aplicação e em `argocd`, `cert-manager`, `cosign-system` e `monitoring`, com as aberturas listadas no detalhe. A API recebe do Traefik e do Prometheus e só sai para o Postgres e o DNS. Na plataforma, só o `argocd-repo-server` e o webhook do policy-controller saem para a internet, pela 443. [Detalhes](#rede-do-cluster) |
| Entrada | *Rate limit* no Traefik (`Middleware` `tasks-api-ratelimit`): média de 400 req/s com *burst* de 200 por host; o excedente recebe 429. O limite corta uma enxurrada, mas não mantém o SLO de latência. O Traefik só repassa a requisição depois de receber o corpo inteiro (`tasks-api-buffering`, até 32 KiB). [Detalhes](#entrada) |
| Banco | A API conecta com o papel `tasks_app`, sem superuser e só com DML nas tabelas do `public`: `SELECT`, `INSERT`, `UPDATE` e `DELETE`, sem `CREATE` no schema e sem permissão de escrita em `schema_migrations`. O initContainer `migrate` conecta com o papel `tasks`, dono do banco e das tabelas ([ADR 0018](adr/0018-api-com-papel-so-dml.md)) |
| Aplicação | SQL parametrizado, validação de entrada, limite de 16 KiB por requisição, erros de banco viram 503 sem detalhe interno, métricas fora do Ingress |
| Segredos | Nenhuma senha no Git nem no state do Terraform (campos *write-only*); Secrets cifrados no datastore do K3s (`--secrets-encryption`). As ServiceAccounts do Alloy, do Grafana, do Loki e do kube-state-metrics tiveram a leitura de Secrets cortada; Traefik, cert-manager e outros componentes continuam lendo Secrets em todo o cluster. O gitleaks não achou segredo em 15/12/2026. [Detalhes](#segredos) |
| Imagem | No `tasks-prod`, a API e o Postgres só entram com a proveniência do CI deste repositório ([Verificação de imagem](entrega.md#verificação-de-imagem)). As 25 imagens da plataforma ficam fora dessa política de admissão. A base é fixada por digest, e as dependências Python têm hash. [Detalhes](#imagem) |
| Repositório | Actions fixadas por SHA; `GITHUB_TOKEN` só leitura, com exceções nos jobs de imagem e atestado; Dependabot e `renovate.json` com 3 dias de espera (o app do Renovate ainda não está instalado); CodeQL pelo *default setup*; secret scanning com push protection e `main` protegida. [Detalhes](#repositório) |

Para verificar a origem de uma imagem publicada:

```bash
gh attestation verify oci://ghcr.io/theunrealryan/homelab-k8s/tasks-api:sha-<SHA> -R theunrealryan/homelab-k8s \
  --signer-workflow theunrealryan/homelab-k8s/.github/workflows/ci.yml --source-ref refs/heads/main
```

Limites conhecidos: a API não tem autenticação, e o Grafana continua em HTTP. A conexão da API com o Postgres não usa TLS: o Postgres roda com `ssl` em `off`, e as conexões do papel `tasks_app` aparecem sem SSL no `pg_stat_ssl`. Pela NetworkPolicy, só a API e o job de backup do mesmo namespace chegam na porta do Postgres. A API conecta como `tasks_app` (`PGUSER` e `PGPASSWORD` do Secret `postgres-api` no container `api`, em `k8s/base/api-deployment.yaml`), e o initContainer `migrate` como `tasks`, dono do banco (`PGUSER=tasks` no ConfigMap e `PGPASSWORD` do Secret `postgres`; `CREATE DATABASE tasks OWNER tasks` em `k8s/base/postgres-initdb.sh`). Quem executa código na API não tem DDL, mas o `migrate` e o superusuário continuam com ele. As senhas chegam aos containers como variáveis de ambiente vindas dos Secrets `postgres` e `postgres-api`; no container do Postgres, isso inclui a do superusuário. Como reportar uma vulnerabilidade está em [SECURITY.md](../SECURITY.md).

### Pods da plataforma

`enforce` do Pod Security por namespace, no Terraform: `restricted` em `argocd`, `cert-manager`, `cosign-system` e `monitoring`. O chart do policy-controller 0.10.8 não define `runAsNonRoot` nem `seccomp` por padrão, então os values preenchem os dois no webhook e no job de limpeza de leases. A imagem do job, `cgr.dev/chainguard/kubectl:latest-dev` no chart, fica fixada por digest, como a do webhook.

- Antes de subir o `enforce`, o `kubectl label --dry-run=server` não listou nenhum pod em violação, e as imagens do prod continuaram sendo verificadas (assinada admitida, sem política recusada).
- `privileged` só no namespace `node-exporter`, que tem apenas o DaemonSet do node-exporter, porque ele usa rede, PID e diretórios do host (com `warn` e `audit` em `baseline`).

O Alloy roda sem root e sem capabilities, e lê os logs pela API do Kubernetes, sem diretório do host. A raiz do sistema de arquivos dele é só leitura; as posições de leitura dos logs ficam num `emptyDir` em `/tmp/alloy` e sobrevivem a um restart do container, não à troca do pod.

O node-exporter usa a rede do nó, onde NetworkPolicy não se aplica; a porta 9100 dele fica aberta na rede do nó.

Conferido com dry-run no servidor dos templates dos charts, hooks incluídos, e com o restart de um Deployment de cada namespace.

### Rede do cluster

Entrada e saída bloqueadas por padrão nos namespaces da aplicação. A API recebe do Traefik e do Prometheus e só sai para o Postgres e o DNS; o Postgres só recebe da API e do job de backup, que só sai para o Postgres e o DNS. No `monitoring`, Loki, Prometheus e Grafana só aceitam os pods que precisam deles.

Em `argocd`, `cert-manager`, `cosign-system` e `monitoring`, a entrada é bloqueada por padrão (`infra/terraform/platform-netpol.tf`). Ficam abertas:

- a porta dos webhooks de admissão (10250 do cert-manager, 8443 do policy-controller, 10250 do Prometheus Operator), que o kube-apiserver chama pela rede do nó;
- a de métricas do cert-manager e a 9090 do policy-controller, só para o Prometheus; no `monitoring`, o Alloy também só recebe do Prometheus (política `alloy`, de `local.monitoring_policies`);
- no Argo CD, as políticas do chart entre controller, repo-server e redis, com métricas só a partir do `monitoring`.

O `argocd-server` não recebe de nenhum pod; a UI abre por `port-forward`, que entra pelo kubelet.

A saída também é bloqueada por padrão nesses quatro namespaces. Todo pod fala com o DNS, com o API server (porta 6443 na rede dos nós, fixada pelo `subnet` do `cluster/k3d.yaml`) e com os pods do próprio namespace. Só o `argocd-repo-server` e o webhook do policy-controller saem para a internet, e só pela 443; a regra é por IP, então vale para qualquer endereço público nessa porta, e exclui as faixas privadas, CGNAT e link-local. O Prometheus alcança pods de qualquer namespace e as portas 9100 e 10250 dos nós; o que limita as portas é a entrada bloqueada nos namespaces de destino. O Grafana, o Loki e o Alloy ficaram sem saída para a internet, então o envio de estatísticas, a checagem de atualização e os plugins pré-instalados do Grafana estão desligados nos values.

Uma `precondition` no Terraform falha o plan se algum IP de nó ficar fora do `node_cidr`.

Em 14/12/2026, depois de reiniciar todos os pods da plataforma: 29 de 29 targets `up`, refresh do Argo sem erro, imagem assinada admitida, imagem sem política recusada e 284 linhas no Loki em 2 min. Do `argocd-server`, o GitHub na 443 e o Postgres do prod ficam bloqueados; o repo-server não sai pela 22.

O job `from-scratch` confere três desses bloqueios no cluster recém-criado, com `tests/controls/run.sh`: um pod no `default` com o label da API e a API do `tasks-dev` não alcançam o Postgres do `tasks-prod`, e a API do `tasks-prod` não alcança a API do Kubernetes. Antes de cada bloqueio, um pod autorizado conecta no mesmo IP e porta.

### Entrada

*Rate limit* no Traefik (`Middleware` `tasks-api-ratelimit`): média de 400 req/s com *burst* de 200 por host; o excedente recebe 429. O load balancer do k3d repassa a conexão em L4 e esconde o IP do cliente, então o limite vale para o tráfego somado de cada ambiente e não segura um cliente que varie o `Host` (maiúsculas ou porta abrem outro balde).

Em 3 rodadas de 10 s a 800 req/s no dev, passaram 4.197, 4.201 e 4.193 requisições (400 × 10 + 200) e o resto voltou 429; a 300 req/s, a taxa do teste de HPA, nenhum 429 em 3 rodadas.

O valor fica acima da capacidade medida: a 300 req/s, abaixo dele, o p99 do k6 já passou de 300 ms em 3 de 5 rodadas em 14/12 e em 1 de 5 em 20/12 ([HPA sob carga](medicoes.md#hpa-sob-carga)). A latência entre 300 e 800 req/s não foi medida. O limite corta uma enxurrada, mas não mantém o SLO de latência.

O rate limit conta requisições, não o tempo que cada uma leva. A API tem 1 worker com 4 threads, e sem buffering o Traefik repassa o corpo enquanto ele chega: 4 `POST` que anunciam 100 bytes e mandam 1 prendem as 4 threads, e `/tasks` e `/ready` ficam sem resposta por 60 s, até o `readTimeout` do Traefik. O `Middleware` `tasks-api-buffering` lê o corpo inteiro antes de abrir a requisição para a API. Medido em Docker com a imagem do prod, no Traefik 3.6.13 e no 3.8.1:

| Situação | Sem buffering | Com buffering |
| --- | --- | --- |
| 8 corpos incompletos, com `Content-Length` ou em blocos (*chunked*), ou 8 streams numa conexão HTTP/2 | `/tasks` passa de 3 s | `/tasks` em até 0,07 s |
| 200 conexões com o cabeçalho pela metade | `/tasks` em 0,01 s | igual; o Traefik só procura a API com o cabeçalho completo e encerra com 400 aos 60 s |
| Corpo de 16 KiB a 32 KiB com `Content-Length` | 413 da API, em JSON | igual |
| Corpo em blocos acima de 16 KiB | 400, ou 502 | 413 |
| Corpo acima de 32 KiB com `Content-Length` | 413 da API, em JSON | 413 do Traefik, em texto |
| Memória do Traefik por conexão presa, com 2.000 abertas e o maior corpo que cada caso segura | 57 a 81 KiB | 47 a 53 KiB |

Nas outras respostas testadas (criar, ler, 304, `HEAD`, `PUT`, 412, lista com `Link`, 400, 404, 405, `OPTIONS` e `DELETE`), status, headers e corpo são os mesmos. O corpo de até 32 KiB fica em memória, porque o limite é menor que o 1 MiB a partir do qual o Traefik usa disco.

Uma segunda medição de memória, com 32.001 bytes enviados em cada uma das 2.000 conexões, deu 79 a 104 KiB por conexão com buffering. O RSS total do Traefik ficou em 289 MiB (3.6.13) e 266 MiB (3.8.1), contra 394 e 294 MiB sem o `Middleware`. A resposta também passa inteira pela memória do Traefik: com 960 *streams* HTTP/2 que pedem uma lista de 243 KB e não a leem, o RSS foi de 239 para 419 MiB no 3.6.13 e de 207 para 465 MiB no 3.8.1. As portas só escutam em `127.0.0.1`.

O rate limit vem antes do buffering na anotação do Ingress. Com 1.000 corpos incompletos abertos de uma vez, ele recusou 471 (3.6.13) e 537 (3.8.1) sem ler o corpo; na ordem inversa, nenhum. A conexão recusada também fica aberta até o corpo chegar ou o `readTimeout` vencer. Cada corpo que não termina vira 499 no Traefik (504 no 3.6.13 sem buffering) e conta como erro no SLO de disponibilidade.

O `Middleware` tem `sync-wave` `-1` para o Argo CD criá-lo antes de mudar o Ingress: um router que cita um middleware inexistente responde 404.

### Segredos

Nenhuma senha no Git nem no state do Terraform (campos *write-only*); Secrets cifrados no datastore do K3s (`--secrets-encryption`).

Os charts do Alloy, do Grafana, do Loki e do kube-state-metrics davam às suas ServiceAccounts leitura de Secrets em todo o cluster, e o do Alloy também leitura dos nós e do `/metrics` do API server. Hoje:

- o Alloy ficou só com pods, logs e namespaces;
- o sidecar do Grafana ficou com uma Role que lê só ConfigMaps do `monitoring`;
- o Loki ficou sem o sidecar de regras, que este projeto não usa;
- o kube-state-metrics ficou sem os coletores de Secrets e ConfigMaps.

Conferido com `kubectl auth can-i get secrets` e `list secrets` nos namespaces `tasks-prod`, `cert-manager`, `argocd` e `monitoring`: `no` para os quatro; para o Alloy, `no` também em `nodes`, `nodes/metrics`, `nodes/proxy` e `/metrics`. O `tests/controls/run.sh` repete a consulta de Secrets para os quatro a cada `from-scratch`, com o Traefik como controle positivo, e confere que o K3s responde `Encryption Status: Enabled`.

Continuam lendo Secrets em todo o cluster os componentes que dependem deles:

- Traefik e cert-manager (certificados TLS);
- prometheus-operator (configuração do Prometheus e do Alertmanager);
- policy-controller (só `get`);
- os controladores do próprio Kubernetes;
- as ServiceAccounts do helm-controller do K3s que instalam o Traefik, com `cluster-admin`.

Em 15/12/2026, o gitleaks 8.30.1 varreu as branches do repositório, 217 commits sem contar os merges (142 na `main`), e não achou segredo.

### Imagem

No `tasks-prod`, a API e o Postgres só entram com a proveniência do CI deste repositório ([Verificação de imagem](entrega.md#verificação-de-imagem)). O `tests/controls/run.sh` confere isso no webhook do cluster, com `--dry-run=server`: a imagem da API que roda no prod é admitida, e a `sha-9484d6d`, sem atestado, é negada pelo policy-controller como container e pela `deny-image-volumes` como volume. O `tests/controls/offline.sh` repete as duas com o cluster sem internet, e ambas são negadas; com a internet de volta, a primeira é admitida e a segunda é negada pela política.

Fora dos namespaces da API, as 25 imagens da plataforma vêm quase todas pela versão do chart ou do K3s, que aponta para uma tag. O policy-controller, o `kubectl` dele e o alert sink são fixados por digest neste repositório. O Renovate proporia as atualizações, se o app estivesse instalado (hoje elas mudam à mão); uma tag reescrita no registry só entraria na próxima troca de pod, e a política de admissão não vale nesses namespaces. A imagem do nó, que roda todo o resto, é fixada por digest no `cluster/k3d.yaml`.

A base é fixada por digest. Em cima dela, o Dockerfile atualiza glibc, OpenSSL e zstd pelo apt, porque o digest atual do `python:3.13-slim` ainda traz as versões com CVE; isso deixa o build dependente do espelho do Debian. A linha sai no PR do Dependabot que trouxer um digest da base com essas versões, conferido com o Trivy na base. Dependências Python diretas e transitivas com hash em `app/requirements.txt`, gerado pelo `pip-compile` e instalado com `--require-hashes --no-deps`; sem pip no runtime.

O Postgres é a imagem oficial fixada por digest em `images/postgres/Dockerfile`, sem o `gosu` (30 HIGH e 1 CRITICAL na stdlib do Go; Trivy 0.77.0, 20/12/2026) nem a chave `ssl-cert-snakeoil`, e passa pelo mesmo scan, SBOM e atestado ([ADR 0016](adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)).

O Trivy escaneia o digest depois do push; com vulnerabilidade HIGH ou CRITICAL que tenha correção, a imagem fica no GHCR sem atestado e o prod a recusa. A proveniência SLSA e um SBOM SPDX gerado pelo syft a partir do digest publicado são atestados e assinados via Sigstore pelo mesmo workflow, e o CI confere os dois com `gh attestation verify`. A proveniência vai para o GHCR, onde o policy-controller a lê; o SBOM fica no armazenamento de atestados do GitHub; o SBOM do BuildKit também fica no registry, sem assinatura.

### Repositório

- Actions fixadas por SHA.
- `GITHUB_TOKEN` só leitura, menos no `image` (`packages: write`) e no `attest` (`packages: write`, `id-token: write`, `attestations: write`), e nos equivalentes `postgres-image` e `postgres-attest`.
- Dependabot para pip, o Dockerfile da API e o do Postgres, as imagens dos manifestos em `k8s/base`, Actions e providers, com 3 dias de espera (`cooldown`) antes de propor uma versão nova.
- `renovate.json` para o que ele não vê (versões no `env` dos workflows, charts do Terraform, imagens dos testes e do K3s), cada uma marcada com um comentário `# renovate:`, só com o gerenciador regex para não duplicar PRs, e com a mesma espera de 3 dias (`minimumReleaseAge`). Versões sem data de publicação, como as do quay.io, passam sem esperar (`timestamp-optional`); com o padrão, o Renovate nunca as proporia. Os dois regex foram conferidos em Python contra os arquivos (uma versão por comentário) e a config contra o schema do Renovate; o app do Renovate ainda não está instalado no repositório, e até lá essas versões sobem à mão.
- CodeQL pelo *default setup* do GitHub, sem workflow no repositório.
- Secret scanning com push protection e `main` protegida.

## CI

`.github/workflows/ci.yml`, em todo PR e push na `main`:

| Job | O que faz |
| --- | --- |
| `app` | pytest com Postgres 18 como *service container*; falha abaixo de 90% de cobertura de linhas. Inclui o fuzz do contrato OpenAPI com Schemathesis, os testes de queda do banco (proxy TCP e `docker network disconnect`) e os de versão e ETag ([API](api.md#contrato)) |
| `manifests` | Renderiza os dois overlays e valida com kubeconform; confere a imagem do Postgres e o label de verificação de imagem do prod; roda `promtool`, o health check do PVC, os testes dos scripts de backup, restore, pós-boot e promoção, shellcheck e Trivy. Qualquer achado do Trivy reprova o job, com exceções que expiram em 14/06/2027. [Detalhes](#job-manifests) |
| `admission-policy` | Em PR e push, só quando mudam `infra/terraform/charts/image-policies/`, `infra/terraform/values/policy-controller.yaml` ou o `ci.yml`. Roda o tester v0.15.1 do policy-controller contra o chart renderizado: a imagem da API e a do Postgres fixadas no overlay do prod passam, a `tasks-api` `sha-9484d6d`, sem bundle, é negada, e as duas do prod são negadas quando a política exige outra branch. [Detalhes](#job-admission-policy) |
| `terraform` | `fmt -check`, `init -backend=false -lockfile=readonly`, `validate` e `terraform test`; um provider ou hash que falte no `.terraform.lock.hcl` reprova o job em vez de mudar o arquivo. Os testes de `infra/terraform/tests/` rodam `plan` com providers simulados, sem cluster: cada `validation` de variável com um valor aceito e um recusado, e invariantes de segurança dos add-ons (Secrets só com `data_wo`, default-deny nos namespaces da plataforma, policy-controller que nega sem política, mantém `failurePolicy: Fail` e sobe sem baixar a raiz TUF, Pod Security `restricted`, Roles do Argo CD sem `delete` em PVC e sem `secrets`, e a precondition do `node_cidr`) |
| `e2e` | Cria o cluster com o mesmo `cluster/k3d.yaml`, importa a imagem, aplica o overlay dev sem o component de TLS (o e2e fica em HTTP, sem cert-manager) e roda, pelo Traefik: o teste de privilégios padrão (`tests/postgres/default-privileges.sh`: o `tasks_app` recebe DML em tabela criada pelo `tasks`, e o job falha se o mesmo teste passar para uma tabela criada pelo `postgres`); o `smoke.sh`; o upgrade, que troca a imagem promovida do overlay pela do build com carga de escrita e leitura ligada (`tests/resilience/rollout.sh`, 0 requisições com falha); a queda do banco, que apaga o pod do Postgres sob carga (`tests/resilience/postgres-outage.sh`); o teste das conexões do load balancer (`tests/ingress/worker-connections.sh`: mais conexões ociosas que o padrão de `worker_connections`, com o smoke e o `kubectl` ainda respondendo); o dos corpos incompletos (`tests/ingress/slow-bodies.sh`: 8 conexões por réplica com 1 dos 100 bytes do corpo, e `/tasks` em 200 em menos de 3 s); e 30 s de carga a 50 req/s com k6 (`loadtest/ci.js`). O upgrade e a queda do banco falham com qualquer resposta fora de 2xx (na queda, também 503 é aceito) e com qualquer timeout; o upgrade falha também com iteração descartada, e a queda, com latência máxima de 5 s ou mais. O job falha se mais de 1% das requisições do `loadtest/ci.js` der erro ou se o k6 descartar iterações; a latência sai no log só como informação ([medições](medicoes.md#upgrade-e-queda-do-banco-no-e2e)) |
| `bootstrap` (workflow separado) | Em todo PR, em todo push na `main`, sob demanda e pelo cron de segunda-feira às 09h17 UTC. O `from-scratch` sobe tudo do zero num runner vazio com o `bootstrap.sh` (que inclui backup e restore, a recuperação a um instante no dev e o `prod-preflight.sh`) e falha se o sync do prod ou um dos smokes falhar. Depois dele rodam o `tests/controls/run.sh` (bloqueios de rede e de imagem), o `tests/controls/offline.sh` (webhook de admissão e status do prod com o cluster sem internet), o `tests/signals/run.sh` (seletores das regras e dos dashboards contra o Prometheus e o Loki vivos), o `tests/rotation/run.sh` (troca da senha do `tasks_app` no dev sob carga), o `tests/rollback/run.sh` (volta do prod com um sync preso no Postgres) e o `tests/reboot/run.sh` (reinício dos nós em outra ordem, com e sem internet, com o mesmo IP em cada um). Não é check obrigatório da `main`. [Detalhes](#job-bootstrap) |
| `image` | Só na `main`: build e push no GHCR com a tag `sha-<SHA>` e SBOM, depois scan com Trivy do digest que foi publicado. Sem permissão de OIDC. O build não usa o cache do Actions: o conteúdo do cache não é assinado nem verificado, e qualquer job da `main` grava no escopo que o build leria. Uma camada vinda do cache entraria na imagem atestada sem o `RUN` rodar de novo |
| `attest` | Só depois do `image` passar: atestado de proveniência do digest escaneado e `gh attestation verify` com o mesmo repositório e workflow que a promoção confere. Uma imagem reprovada no scan fica no GHCR sem atestado, e o policy-controller do prod a recusa. [Detalhes](#job-attest) |
| `sbom` | Gera o SBOM SPDX do digest publicado com o `anchore/sbom-action`, só com `packages: read`. Fica fora do `attest`, porque a identidade OIDC desse job é a que o policy-controller aceita |
| `postgres-check` | Constrói `images/postgres` e reprova se o Trivy achar HIGH ou CRITICAL com correção, ou segredo, na imagem. Sobe o container, confere que roda como UID 999, que aceita conexão e que não tem `gosu` nem a chave do `ssl-cert-snakeoil`. Roda `tests/pitr/restart-rpo.sh` e `tests/pitr/gap.sh` (com um segmento de WAL ausente ou truncado, a recuperação até o fim do arquivo falha; até um instante anterior à lacuna, funciona) e o `tests/backup/verify.sh`, da [prova da cópia antes de recriar o cluster](runbooks/recriar-cluster.md#4-provar-que-a-cópia-tem-os-dados) |
| `postgres-image`, `postgres-sbom`, `postgres-attest` | Mesmo desenho dos jobs `image`, `sbom` e `attest`, para `ghcr.io/<OWNER>/homelab-k8s/postgres` (contexto `images/postgres`): só na `main`, mesmas permissões, mesmo BuildKit, sem cache do Actions, scan do digest publicado e atestado de proveniência e de SBOM com a identidade de `ci.yml@refs/heads/main`. O SBOM viaja no artefato `postgres-sbom` |
| `rescan` (workflow separado) | Sob demanda e pelo cron de segunda-feira às 10h23 UTC: Trivy em cada imagem que o overlay do prod fixa e na do alert sink (`alert_sink_image`, em `infra/terraform/variables.tf`). Achado HIGH ou CRITICAL com correção falha o job se a imagem for deste repositório e vira aviso se for de terceiros. Avisa também quando há patch novo do K3s no minor do `cluster/k3d.yaml`. [Detalhes](#job-rescan) |
| `recreate` (workflow separado) | Sob demanda e em PR que muda `cluster/k3d.yaml`, o Postgres de `k8s/base` ou um script de subida, backup ou restore. Sobe o K3s antigo, grava dados pela API, apaga o cluster, sobe o novo e falha se as linhas do dev e do prod não voltarem iguais pela cópia cifrada. Não é check obrigatório da `main`. [Detalhes](runbooks/recriar-cluster.md#ensaio) |

Os binários baixados no CI (k3d, k6, kubeconform e age) e o CRD do `ServiceMonitor` usado no e2e são conferidos por sha256.

### Job manifests

Renderiza os dois overlays e valida com kubeconform (inclui o schema do `ServiceMonitor`), com os schemas do minor do Kubernetes lido da imagem em `cluster/k3d.yaml`. Os schemas vêm por git, de um commit fixado de cada catálogo, e um CRD de um grupo novo pede o nome do grupo na lista do passo. Se a leitura falhar ou o minor não tiver schema, o job reprova. Além disso, o job:

- confere o label de verificação de imagem no namespace do prod, que o StatefulSet, o CronJob de backup e o serviço do CI usam a mesma imagem do Postgres do GHCR deste repositório (nenhum `image: postgres:` oficial sobra) e que o template da política tem o glob do Postgres;
- roda `tests/ops/run.sh`, com `kubectl`, `git` e `gh` simulados: o `post-reboot.sh` só sai com 0 com tudo pronto e sem status velho; o `slo-gate.sh` recusa com queima rápida, sem a coleta do Traefik e sem a série de requisições do prod; o `prod-preflight.sh` recusa a política que não cobre a imagem ou não está em `enforce`, o namespace sem o label, um PV com `Delete` e um atestado recusado;
- roda `promtool check rules` e os testes de regras de `tests/prometheus/` ([SLOs](observabilidade.md#slos));
- roda o health check em Lua do PVC no CLI do Argo CD contra os manifestos de `tests/argocd-health/` e compara o status com o prefixo de cada arquivo;
- roda `tests/backup/partial.sh` (o script do job de backup apaga dumps parciais antigos, limpa ao receber SIGTERM e espera o Postgres por até 600 s, com as ferramentas do Postgres simuladas) e `tests/backup/run.sh` (o `restore.sh` devolve à API a contagem de réplicas que leu e aborta com 0 réplicas sem `REPLICAS`; o `offsite-backup.sh` falha sem o state do Terraform, espera o cluster e o dump do dia sem um namespace segurar o outro, desiste de um comando travado e pula um dump vazio; `kubectl`, `docker` e `age` simulados);
- roda `tests/k3s-patch/run.sh`, com o `curl` simulado: o `k3s-patch.sh` avisa com uma versão antiga, não avisa com a atual, avisa quando o minor está três ou mais atrás do mais novo e falha quando a consulta não responde ou volta sem uma versão do minor;
- roda o shellcheck, fixado por digest, em todos os `.sh` versionados com `--severity=warning`, então só aviso ou erro reprova o job;
- roda o Trivy, na mesma imagem fixada por digest do scan da imagem, procurando configuração insegura HIGH ou CRITICAL nos dois overlays renderizados, no `infra/terraform`, no Dockerfile da API e no do Postgres (`images/postgres`), e segredos no repositório; qualquer achado reprova o job.

As exceções do Trivy ficam em `.trivyignore.yaml`, cada uma presa ao arquivo onde aparece e com validade até 14/06/2027, quando o achado volta a reprovar o job:

- o `KSV-0109` no ConfigMap do initdb dos dois overlays, que casa com a palavra `PASSWORD` do `CREATE ROLE`;
- o `KUBE-0002` no `platform-internet-egress.tf`, a única saída para `0.0.0.0/0` (TCP 443, sem faixas privadas).

O motivo de cada uma está no arquivo. A exceção vale para o arquivo todo: outro ConfigMap com `PASSWORD` nos overlays, ou outra saída para `0.0.0.0/0` naquele `.tf`, também passaria até a validade.

A imagem do Postgres não é atualizada pelo Dependabot: ele atualiza só a base em `images/postgres/Dockerfile`, e a referência nos três arquivos muda à mão depois que o CI publica e atesta o digest. O PR que atualiza o digest da base Python também nasce vermelho: o passo que compara a base do `app/Dockerfile` com a do alert-sink exige o mesmo digest em `infra/terraform/variables.tf`.

O job também falha se `enable-oci11` aparecer com valor diferente de `"false"` em `infra/terraform/values/policy-controller.yaml` e, em PR, se algum arquivo do chart `image-policies` (fora o `Chart.yaml`) mudar sem a `version` do `Chart.yaml` mudar, porque o provider do Helm só aplica mudança no chart local quando a versão sobe.

### Job admission-policy

Em PR e push, só quando mudam `infra/terraform/charts/image-policies/`, `infra/terraform/values/policy-controller.yaml` ou o `ci.yml` (o job `admission-changes` decide, como o `changes` do `bootstrap`).

O job baixa o `tester-linux-amd64` da v0.15.1 do policy-controller, confere o sha256 fixado no workflow e o do `policy-controller_checksums.txt` da release, renderiza o chart com `helm template` para este repositório e roda o tester sem `-enable-oci11`: a imagem da API e a do Postgres fixadas no overlay do prod passam, e a `tasks-api` `sha-9484d6d`, sem bundle, é negada com `no valid bundles exist in registry`.

Esse caso sozinho não testa a identidade: com `issuer` e `subject` trocados por `.*`, a `sha-9484d6d` continua negada com a mesma mensagem, porque não tem bundle nenhum. Por isso o job troca `@refs/heads/main` por `@refs/heads/nope` nas duas políticas e exige que as imagens do prod sejam negadas com `no matching CertificateIdentity found`. A troca só alcança a branch: um `subjectRegExp` que aceitasse o `ci.yml` de qualquer repositório ainda seria negado por ela. Por isso o job também exige que cada política tenha uma identidade só, igual ao `issuer` do GitHub Actions e ao `ci.yml` deste repositório na `main`.

O tester lê o GHCR público sem credencial. Só `contents: read`.

### Job bootstrap

Em todo PR, em todo push na `main`, sob demanda e pelo cron de segunda-feira às 09h17 UTC. Em PR e em push, o job `changes` só libera o job `from-scratch` se a mudança toca um dos caminhos do passo `filter` em `.github/workflows/bootstrap.yml`.

O `from-scratch` sobe tudo do zero num runner vazio com o `bootstrap.sh` e falha se o sync do prod ou um dos smokes falhar; em falha, imprime pods, o Application e os eventos. Depois do script, roda `tests/controls/run.sh` ([Rede do cluster](#rede-do-cluster) e [Imagem](#imagem)), `tests/controls/offline.sh`, `tests/signals/run.sh`, `tests/rotation/run.sh`, `tests/rollback/run.sh` ([Voltar com um sync preso](entrega.md#voltar-com-um-sync-preso)) e, por último, `tests/reboot/run.sh` ([Subir do zero](bootstrap.md#subir-do-zero)). O `offline.sh` rejeita, na chain `DOCKER-USER` do runner, o que sai da rede do k3d para fora dela, e confere que `ghcr.io` e o espelho TUF deixam de responder enquanto os kubelets dos três nós e o Postgres do prod continuam acessíveis. Nesse estado, os pods do webhook são recriados e têm de ficar `Ready`, um container da API do prod é parado e o status dele tem de mudar na API do Kubernetes, e nenhuma imagem pode ser admitida. A regra sai num `trap`, mesmo em falha. O passo levou 52 s no [run 51652458539](https://github.com/theunrealryan/homelab-k8s/actions/runs/51652458539). Mudanças em `tests/controls/`, `tests/signals/`, `tests/rotation/`, `tests/pitr/`, `tests/reboot/` e `tests/rollback/` também liberam o job num PR.

Num PR, o job testa o commit da branch, sem a `main` por baixo. O run do push testa o resultado do merge, que é o commit que o prod sincroniza.

Não é check obrigatório da `main`, que exige `app`, `manifests`, `terraform` e `e2e`; vira bloqueante se entrar nas regras.

### Job attest

Só depois do `image` passar: atestado de proveniência do digest escaneado e `gh attestation verify` com o mesmo repositório e workflow que a promoção confere. Uma imagem reprovada no scan fica no GHCR sem atestado, e o policy-controller do prod a recusa.

O SBOM chega como artefato do job `sbom` e é atestado aqui. Com `id-token: write` rodam só actions do próprio GitHub (`actions/attest` e `actions/download-artifact`) e ferramentas que já vêm no runner: `docker login` para o GHCR, `gh` e `jq`.

### Job rescan

Sob demanda, pelo cron de segunda-feira às 10h23 UTC e em PR que muda o `rescan.yml` ou o `scripts/k3s-patch.sh`: Trivy em cada imagem que o overlay do prod fixa e na do alert sink (`alert_sink_image`, em `infra/terraform/variables.tf`), que roda no `monitoring` e o overlay não lista. Achado HIGH ou CRITICAL com correção falha o job se a imagem for deste repositório; numa imagem de terceiros, vira aviso para trocar o digest quando o upstream reconstruir.

O job `k3s-patch`, no mesmo workflow, roda `scripts/k3s-patch.sh`: lê a versão do K3s em `cluster/k3d.yaml` e compara com a do canal do mesmo minor em `https://update.k3s.io/v1-release/channels`, a lista de versões estáveis que o K3s publica. Versão mais nova no canal vira aviso na execução, como a imagem de terceiros, e o job passa. O mesmo aviso sai quando o minor está três ou mais atrás do canal `latest`, porque o canal de um minor sem suporte continua respondendo e o último patch dele parece em dia: em 24/12/2026, com o `k3d.yaml` na 1.34.13, minor encerrado em 27/10/2026, o script dizia "em dia". Se a consulta falhar, ou se a resposta não trouxer uma versão daquele minor, o job reprova em vez de dizer que está em dia. Ele olha o arquivo, não o cluster que está no ar ([Versão do K3s](bootstrap.md#versão-do-k3s)).

Na primeira rodada local, a API saiu limpa e o `postgres:18.7` oficial teve 12 HIGH corrigidos no Debian (glibc, OpenSSL, zstd) em 15/12/2026, e 14 em 20/12/2026 (Trivy 0.77.0). Com o Postgres construído aqui, o job falha por ele também ([ADR 0016](adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)).

O alert sink roda o `python:3.13-slim` direto, sem o `apt` que o Dockerfile da API executa por cima. Em 22/12/2026 (Trivy 0.77.0), a camada Debian saiu sem achados e os pacotes Python da imagem tiveram 5 HIGH corrigidos (msgpack, setuptools e urllib3): o job passou com um aviso, como previsto para imagem de terceiros.
