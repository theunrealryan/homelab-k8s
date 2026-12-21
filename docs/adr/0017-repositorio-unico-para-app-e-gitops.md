# 0017. Repositório único para a aplicação e o GitOps

Status: Aceita

Data: 2026-12-21

## Contexto

Este repositório guarda a API (`app/`), a imagem do Postgres (`images/postgres/`), os manifests (`k8s/`), o Terraform (`infra/terraform/`) e o workflow do CI. O Argo CD lê `k8s/overlays/prod` da `main` do mesmo repositório. A divisão comum seria um repositório para o código da aplicação e outro para a configuração e o estado do GitOps.

Quatro pontos do código decidem a questão:

- A identidade do atestado é `.github/workflows/ci.yml@refs/heads/main` deste repositório. A `ClusterImagePolicy` do prod, o `gh attestation verify` da promoção e o `scripts/prod-preflight.sh` confiam nela ([ADR 0010](0010-verificacao-de-imagem-no-prod.md), [ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)).
- O PR de promoção grava `newTag` e `digest` nos overlays do mesmo Git que o Argo CD lê ([Entrega](../entrega.md#promover-de-dev-para-prod)).
- A migration SQL mora em `app/tasks_api/migrations/` e roda num initContainer com a imagem da API ([ADR 0005](0005-migrations-em-initcontainer.md)). O código e o schema que ele espera andam na mesma revisão.
- O repositório tem um mantenedor, e uma mudança costuma tocar código, manifest e teste ao mesmo tempo.

## Decisão

Aplicação, manifests, Terraform, imagens e CI ficam num repositório só. Um PR muda código, manifest e teste juntos, com os mesmos checks obrigatórios, e a promoção para o prod é um segundo PR no mesmo repositório.

## Alternativas

- Repositório da aplicação separado do de configuração e GitOps. O CI da aplicação publicaria a imagem, e um bot abriria um PR com o digest no repositório de configuração. Custo: o bot precisaria de um token ou de um GitHub App com escrita no outro repositório, e a identidade que a política do prod aceita deixaria de ser o `ci.yml` do repositório que contém os overlays. A política, o `prod-preflight.sh` e o `gh attestation verify` teriam de aceitar a identidade do repositório da aplicação e conferir que o digest do overlay vem de lá. Uma mudança de código com manifest viraria dois PRs em dois repositórios.

## Consequências

- Os commits `chore(deploy): promote` dividem o histórico com os commits de código.
- O Argo CD lê um repositório que também tem código. O Application lê só `k8s/overlays/prod`, e o AppProject `tasks-prod` aceita só este repositório, mas o repo-server clona o repositório inteiro.
- Não há separação de permissões entre a aplicação e a plataforma: quem aprova um PR de código aprova também um de manifest ou de Terraform. Com um mantenedor, isso já é verdade hoje ([Escopo e limites](../arquitetura.md#escopo-e-limites)).
- Nenhum token de escrita cruza repositórios, e a identidade que a política do prod aceita continua sendo uma só.

## Gatilho de revisão

Separar os repositórios quando houver uma segunda aplicação, um segundo mantenedor ou permissões diferentes para a aplicação e para a plataforma. Nesse caso, a política do prod passa a aceitar a identidade do repositório da aplicação, e o PR de promoção vira o ponto de contato entre os dois.
