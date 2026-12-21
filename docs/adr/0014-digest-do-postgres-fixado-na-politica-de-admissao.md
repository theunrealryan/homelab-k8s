# 0014. Digest do Postgres fixado na política de admissão

Status: Substituída pela [ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md). Substituiu a parte do Postgres da [ADR 0010](0010-verificacao-de-imagem-no-prod.md)

Data: 2026-12-19

## Contexto

O Postgres roda com a imagem oficial `library/postgres`. O CI do repositório não a constrói, então ela não tem atestado SLSA e não passa pela política keyless da API (`.github/workflows/ci.yml@refs/heads/main`). Com `no-match-policy: deny`, o `tasks-prod` precisa de uma política própria para admitir o pod do Postgres.

A ADR 0010 começou com um glob, `index.docker.io/library/postgres@sha256:*`, e recusou o digest exato com o argumento de que ele duplicaria o valor do StatefulSet e travaria o upgrade. Depois a política passou a exigir o digest exato, e a 0010 ganhou uma nota que descrevia a troca sem dizer o porquê. Esta ADR registra o porquê e substitui só a parte do Postgres da 0010. A política da API continua como está lá.

## Decisão

A `ClusterImagePolicy` `postgres-official` admite uma única referência, `index.docker.io/library/postgres@sha256:<digest>`, com `static.action: pass`. O digest é o mesmo que o StatefulSet, o CronJob de backup e o serviço do job `app` do CI usam.

O glob `postgres@sha256:*` admitiria qualquer digest já publicado de `library/postgres`, inclusive um que ninguém no repositório revisou. O digest exato admite só o que o repositório fixou e o CI conferiu. Como a imagem não tem atestado, o digest na política é a única prova de origem que o prod tem para ela.

## Alternativas

- Glob `postgres@sha256:*`: era a primeira versão da 0010. Evita editar a política a cada bump, mas admite qualquer digest publicado de `library/postgres`. Recusada pelo motivo da Decisão.
- Kyverno com `verifyImages`: a [documentação do Kyverno 1.18](https://release-1-18-0.kyverno.io/docs/policy-types/cluster-policy/verify-images/overview/) diz que a regra roda nos webhooks de mutação e de validação e que aceita atestadores keyless do Sigstore e `attestations`, então cobriria a API. Mas troca o controller de admissão inteiro: a [instalação padrão](https://release-1-18-0.kyverno.io/docs/installation/) tem quatro Deployments (admission, background, reports e cleanup, os três últimos opcionais) e as CRDs próprias. Seria preciso reescrever as duas políticas e repetir o que a 0010 mediu no policy-controller, tudo para tratar um digest.
- Ratify: o [quick start da versão 1.4](https://ratify.dev/docs/quick-start) lista o OPA Gatekeeper v3.18 ou superior como pré-requisito, e a recusa do exemplo vem do webhook `validation.gatekeeper.sh`. Adotar o Ratify traz o Gatekeeper junto, e o policy-controller continuaria no cluster para a API.

## Consequências

O digest do Postgres aparece em quatro arquivos, e um bump mexe nos quatro: `k8s/base/postgres-statefulset.yaml`, `k8s/base/postgres-backup.yaml`, o serviço do job `app` em `.github/workflows/ci.yml` e a `postgres-official` em `infra/terraform/charts/image-policies/templates/policies.yaml`.

O job `manifests` do CI (`.github/workflows/ci.yml`, passo "One Postgres digest across the StatefulSet, the backup job, CI and the prod image policy"; nome atual do passo: One Postgres image across…) falha se os quatro digests não forem o mesmo.

A ordem do bump é fixa: o `terraform apply` da política vem antes do sync do prod no Argo CD. O StatefulSet apaga o `postgres-0` antes de criar o novo, e com a política ainda no digest antigo o pod novo seria barrado na admissão. O `scripts/prod-preflight.sh <SHA>` lê o digest do StatefulSet e do CronJob de backup nessa revisão, compara com o padrão da `ClusterImagePolicy` `postgres-official` no cluster e sai com 1 se a política ainda não o aceita.

O Dependabot atualiza os manifestos de `k8s/base`, mas não o serviço do `ci.yml` nem a política do Terraform. Por isso o PR dele para o Postgres nasce vermelho: o passo do `manifests` acima falha até alguém acertar o `ci.yml` e a política no mesmo PR ([Segurança e CI, job `manifests`](../seguranca.md#ci)). O vermelho é intencional: o digest novo só chega ao prod depois de alguém conferi-lo nos quatro arquivos.

Uma referência só por tag continua passando se o webhook de mutação resolver o digest e ele for o fixado.

## Gatilho de revisão

Revisar até 15/01/2027, o prazo da [ADR 0002](0002-postgres-em-statefulset-sem-operador.md) para os 12 HIGH do `postgres:18.7`. Se a imagem do Postgres passar a ser construída neste repositório, ela ganha atestado e entra na política keyless da API, e o pin por digest sai da política (e do passo do CI que o confere).

Reversão: trocar o digest do `policies.yaml` pelo glob `index.docker.io/library/postgres@sha256:*` e tirar a conferência da política do passo do `manifests`.
