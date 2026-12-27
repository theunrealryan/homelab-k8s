# 0016. Imagem do Postgres construída e atestada neste repositório

Status: Aceita. Substitui a [ADR 0014](0014-digest-do-postgres-fixado-na-politica-de-admissao.md) e encerra a aceitação de risco da [ADR 0002](0002-postgres-em-statefulset-sem-operador.md)

Data: 2026-12-20

> Atualizada depois (24/12/2026): uma troca de major muda também o `PGDATA`, que o `images/postgres/Dockerfile` fixa em `/var/lib/postgresql/18/docker`, além do `PATH` e do `PG_MAJOR` citados nas Consequências.

## Contexto

O Postgres rodava com a imagem oficial fixada por digest, sem atestado do CI, e o prod a admitia por uma política estática ([ADR 0014](0014-digest-do-postgres-fixado-na-politica-de-admissao.md)). A [ADR 0002](0002-postgres-em-statefulset-sem-operador.md) aceitava os HIGH dessa imagem até 15/01/2027 e previa construí-la aqui se o upstream não corrigisse.

Trivy 0.77.0 (a imagem do CI, fixada por digest), com `--severity HIGH,CRITICAL --ignore-unfixed`, em 20/12/2026:

| Imagem | Debian | `usr/local/bin/gosu` | Segredo |
| --- | --- | --- | --- |
| `postgres:18.7@sha256:64c8b0d3…` (a fixada até aqui) | 14 HIGH | 30 HIGH e 1 CRITICAL | HIGH em `/etc/ssl/private/ssl-cert-snakeoil.key` |
| `postgres:18.7@sha256:5bf055c7…` (o índice atual da tag) | 0 | 30 HIGH e 1 CRITICAL | o mesmo HIGH |

O upstream corrigiu o Debian, mas o `gosu` compilado com o Go 1.24.6 continua com 31 achados na stdlib, e a chave `ssl-cert-snakeoil.key` é gerada no build pelo pacote `ssl-cert`. Subir o digest não zera o scan.

O pod já roda como UID 999 (`runAsNonRoot`, `runAsUser: 999`). O `docker-entrypoint.sh` só chama o `gosu` quando o processo é root, e o Postgres do repositório não usa SSL (`ssl = off`), então nenhum dos dois é usado.

## Decisão

`images/postgres/Dockerfile` parte de `postgres:18.7@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`, remove `/usr/local/bin/gosu`, a chave e o certificado do `ssl-cert-snakeoil` e define `USER postgres`. Sem `apt upgrade`: o scan da base já não tem achado no Debian, e o build não passa a depender do espelho.

O CI constrói essa imagem com os jobs `postgres-image`, `postgres-sbom` e `postgres-attest`, que repetem os da API: mesmas permissões, mesmo BuildKit fixado, sem cache do Actions, scan do digest publicado antes do atestado e atestado de proveniência e de SBOM com a identidade de `ci.yml@refs/heads/main`. O job `postgres-check` roda em todo PR: constrói a imagem, escaneia com o mesmo Trivy, sobe o container e confere UID 999, conexão e ausência de `gosu` e da chave.

O build roda em todo push na `main`, como o da API. Um filtro por caminho exigiria um job `changes` e uma cadeia de `needs` que tolere jobs pulados, para economizar um build, e deixaria a imagem sem rebuild quando só uma ação do workflow mudasse.

A `ClusterImagePolicy` `postgres-provenance` substitui a `postgres-official`. Ela tem a mesma forma da política da API: `ghcr.io/<OWNER>/homelab-k8s/postgres@sha256:*`, identidade do Fulcio para `.github/workflows/ci.yml@refs/heads/main` e atestado `https://slsa.dev/provenance/v1`. O StatefulSet, o CronJob de backup e o serviço do job `app` do CI usam a mesma referência `postgres:sha-<SHA>@sha256:<digest>`.

## Alternativas

- Subir só o digest para o `5bf055…` e aceitar o `gosu` com exceção datada: zera o Debian, mas deixa 31 achados no `gosu`, a chave e uma exceção com a lista de CVEs para renovar. O `gosu` não é executado no pod. Recusada: retirar um binário que ninguém usa custa uma linha de Dockerfile, e a exceção esconderia achados novos naquele arquivo.
- Kyverno com `verifyImages`: as razões da [ADR 0014](0014-digest-do-postgres-fixado-na-politica-de-admissao.md) valem igual. Troca o controller de admissão inteiro para tratar uma imagem que o policy-controller já verifica pelo mesmo caminho da API.
- Manter o digest da imagem oficial na política: continua sem atestado, e o digest na política segue como única prova de origem. Os 31 achados do `gosu` e a chave ficariam na imagem.
- Imagem endurecida de terceiros (Chainguard ou similar): o atestado passaria a ser do fornecedor e não deste repositório. Na documentação da Chainguard, as imagens gratuitas só têm as tags `latest` e `latest-dev`, e as versões fixas ficam nas imagens de produção ([Chainguard Docs](https://www.chainguard.dev/docs/chainguard/containers/concepts/container-categories)).

## Consequências

- O bump do Postgres passa por três arquivos, que o passo "One Postgres image…" do job `manifests` obriga a ter a mesma referência: `k8s/base/postgres-statefulset.yaml`, `k8s/base/postgres-backup.yaml` e o serviço do job `app` em `.github/workflows/ci.yml`. A política não guarda digest, então um bump não pede mais `terraform apply`. O passo confere também que o template da política tem o glob `ghcr.io/<OWNER>/homelab-k8s/postgres@sha256:*`.
- A política admite qualquer digest que o `ci.yml` da `main` tenha atestado, como a da API. Um digest antigo e vulnerável continua admitido; quem limita o que roda é o manifesto, e o `rescan` falha se a imagem fixada no overlay do prod tiver HIGH ou CRITICAL com correção, como já falha para a API.
- O bump segue a ordem: o Dependabot propõe a base em `images/postgres/Dockerfile` (majors ignorados), o merge faz o CI publicar e atestar o digest novo, e outro PR troca a referência nos três arquivos depois do Trivy no digest. O `scripts/prod-preflight.sh <SHA>` roda o `gh attestation verify` nesse digest (repositório, workflow `ci.yml`, `refs/heads/main` e predicado `https://slsa.dev/provenance/v1`) e sai com 1 se não houver atestado, se a `postgres-provenance` não estiver com `mode: enforce` ou se o namespace `tasks-prod` estiver sem o label `policy.sigstore.dev/include=true`. O Dependabot não toca mais as imagens do `k8s/base`.
- A primeira troca exige a política antes do sync: o `terraform apply` cria a `postgres-provenance` e remove a `postgres-official`, e o `scripts/prod-preflight.sh <SHA>` sai com 1 se a política do cluster não tiver o padrão do repositório da imagem pedida. Entre o `apply` e o sync, o prod roda a imagem oficial sem política que a admita: o `postgres-0` só é recriado pelo sync, mas uma recriação dele ou um Job do CronJob de backup (21h, `America/Belem`) criado nessa janela seria barrado. O `prod-preflight.sh` não cobre isso; o `apply` e o sync se fazem em sequência e longe das 21h.
- O release `image-policies` usa um chart local, e o provider do Helm só vê mudança no template quando o `version` do `Chart.yaml` sobe. A troca das políticas veio com o `terraform plan` sem mudanças até a versão passar de 0.1.3 para 0.1.4; mexer em `policies.yaml` sem subir a versão não chega ao cluster.
- A imagem tem uma camada só: o estágio `base` apaga os arquivos e o final é `FROM scratch` com `COPY --from=base / /`. Na primeira versão, um `RUN rm` em cima da oficial, o `gosu` e a chave snakeoil sumiam do sistema de arquivos montado, mas continuavam nas camadas da base publicadas no GHCR, e um scanner que lê camada por camada ainda os achava; o Trivy, que aplica os whiteouts, não mostrava. O `postgres-check` falha se a imagem tiver mais de uma camada. Em troca, o `ENV`, o `USER`, o `ENTRYPOINT` e o resto da configuração da oficial são repetidos no Dockerfile, e uma troca de major (que o Dependabot ignora) precisa atualizar o `PATH` e o `PG_MAJOR` à mão.
- A imagem não sobe como root. `docker run --user 0:0` falha com `gosu: not found`, e o [restore avulso](../backup-dr.md#cópia-fora-do-cluster) roda sem `--user`, porque o `USER postgres` da imagem basta.
- A política foi testada com o `policy-tester` v0.15.1 contra o digest publicado, com e sem `-enable-oci11`. Nos dois casos a verificação passou.
- A troca em 20/12/2026 foi medida com `curl -m 2` em `/ready`, por HTTPS na 8443, com `sleep 0.5` entre as requisições, enquanto o `postgres-0` era recriado. No prod, 4 sondas ficaram sem resposta (código 000, timeout de 2 s cada), em 7,9 s da primeira à última falha. No dev, 27 sondas falharam em 27,9 s: 6 sem resposta e 21 com 503. O dev tem 1 réplica da API, que ficou não pronta até a readiness voltar, e o prod tem 2. Essa é a leitura dos logs, e não uma causa separada por medição. A contagem de tarefas antes e depois bateu no dev; no prod havia 0 tarefas, então a contagem não diferencia nada lá. O backup pela imagem nova passou pelo restore verificado.
- A troca para a imagem de uma camada, no mesmo dia e com a mesma sonda: `gh attestation verify` do digest e `prod-preflight.sh` com saída 0 antes do sync. No prod, 5 sondas sem resposta (código 000) em 11,5 s da primeira à última falha. No dev, 49 sondas falharam em 47,7 s, a primeira sem resposta e a última com 503. Nos dois, o backup pelo CronJob antes e depois passou pelo restore verificado, com 6 tarefas no dev antes e depois e 0 no prod.
- Custo: 3 jobs de CI na `main` (`postgres-image`, `postgres-sbom` e `postgres-attest`), 1 pacote no GHCR e um PR manual para fixar cada digest novo.

## Gatilho de revisão

Revisar se o Trivy voltar a achar HIGH ou CRITICAL com correção na imagem publicada, e se o job `postgres-check` passar a precisar de mais que remover arquivos da imagem oficial. Nesse caso o Dockerfile ganha o `apt upgrade` da API.

Reversão, nesta ordem. O passo "One Postgres image…" do job `manifests` reprova a imagem oficial, e uma mudança em `policies.yaml` só chega ao cluster com o `version` do `Chart.yaml` maior.

1. Manter a `postgres-provenance` e acrescentar em `policies.yaml` uma política estática para o digest oficial.
2. Subir o `version` do `infra/terraform/charts/image-policies/Chart.yaml`.
3. Ajustar o passo "One Postgres image…" do job `manifests`, o job `admission-policy`, que conta as políticas e testa a imagem do GHCR, e o `scripts/prod-preflight.sh`, que também recusa uma referência fora do GHCR.
4. No mesmo PR, apontar o StatefulSet, o CronJob e o serviço do CI para o digest oficial.
5. Depois do merge, rodar o `terraform apply`.
6. Só então fazer o sync do prod no Argo CD.
