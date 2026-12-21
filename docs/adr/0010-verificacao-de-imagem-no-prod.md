# 0010. Verificação de proveniência da imagem no prod

Status: Aceita. Parte do Postgres substituída pela [ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)

Data: 2026-12-14

## Contexto

O CI publica a imagem da API no GHCR com proveniência SLSA assinada pelo Sigstore, e a promoção do prod confere essa proveniência com `gh attestation verify` antes do PR. Nada no cluster impedia rodar no `tasks-prod` uma imagem sem essa origem. Por exemplo, um `kubectl set image` ou uma imagem local importada no k3d.

## Decisão

- policy-controller do Sigstore pelo Terraform, chart 0.10.8. O chart traz a v0.13.1, e a imagem foi trocada pela v0.15.1, fixada por digest, por causa da descoberta por *referrers* do OCI 1.1. Essa descoberta não é mais usada: com `enable-oci11` desligado, o bundle é verificado pelo caminho do cosign v3 (`VerifyImageAttestations`), que é o que a v0.15.1 usa (cosign v3.0.5 no `go.mod`).
- Opt-in por label só no `tasks-prod`. Antes do PR, o dev roda a `tasks-api:dev`, importada localmente e sem atestado.
- `ClusterImagePolicy` keyless com `signatureFormat: bundle`: identidade do Fulcio para `.github/workflows/ci.yml@refs/heads/main` deste repositório e atestado com `predicateType` `https://slsa.dev/provenance/v1`. O Postgres passa pela política keyless `postgres-provenance` ([ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)), e a política estática `postgres-official` foi removida. `no-match-policy: deny`.
- `enable-oci11` desligado, o padrão. O `actions/attest` grava o bundle na tag de fallback `sha256-<digest>` e não na tag `.att` do cosign, e o `VerifyImageAttestations` do cosign v3, o caminho da v0.15.1 com a flag desligada, acha e verifica o bundle por essa tag. Até 20/12/2026 a flag ficou ligada. Com ela, a v0.15.1 aceita como atestado qualquer *referrer* OCI 1.1 cujo `artifactType` contenha `in-toto`, sem verificar assinatura, certificado nem Rekor. O PR [sigstore/policy-controller#1971](https://github.com/sigstore/policy-controller/pull/1971), aberto e sem merge em 20/12/2026, corrige isso no upstream.
- As políticas ficam num chart local (`infra/terraform/charts/image-policies`) aplicado depois do chart, que cria as CRDs.
- O label fica no `namespace.yaml` do prod, fora do Argo CD, e o CI confere que ele existe.

## Alternativas

- Manter só o `gh attestation verify` na promoção: não impedia rodar no `tasks-prod` uma imagem sem essa origem, como um `kubectl set image` ou uma imagem local importada no k3d.
- `replace_triggered_by` no release das políticas: não adotado porque, no teste, recriou as políticas numa atualização *in-place* do chart e abriu uma janela em que nenhum pod novo do prod era admitido.

## Consequências

- A imagem do prod foi admitida, e foi negada quando a identidade exigida mudou para outra branch. Uma imagem antiga do CI, de antes do `push-to-registry`, foi negada por não ter bundle no registry.
- O `policy-tester` da v0.15.1, com a política da API renderizada do chart, mediu a flag nos dois estados. A imagem do prod passou com a flag ligada e desligada; a mesma imagem com a identidade trocada para `@refs/heads/nope` e a `sha-9484d6d`, sem bundle, foram negadas nos dois. Num registry local, uma imagem com um *referrer* `application/vnd.in-toto+json` e um DSSE com assinatura inválida passou com a flag ligada e foi negada com ela desligada (`no valid bundles exist in registry`). O GHCR responde 404 à API de *referrers*, e o único *referrer* da tag de fallback tem `artifactType` `application/vnd.dev.sigstore.bundle.v0.3+json`, que a descoberta OCI 1.1 da v0.15.1 ignora; a imagem real sempre foi aceita pelo caminho do cosign.
- Depois do `terraform apply` sem a flag e de um `rollout restart` do webhook, em 20/12/2026, pods em `--dry-run=server` no `tasks-prod`: a API e o Postgres do prod foram admitidos, a `sha-9484d6d` foi negada com `attestation keyless validation failed` e `busybox:1.36` por não ter política. Um `rollout restart` da API no prod passou com 52 sondas em `/ready`, nenhuma falha. O webhook não registrou no log a releitura do ConfigMap, então o restart foi feito para não depender dela.
- O job `admission-policy` do CI roda o `policy-tester` da v0.15.1, com o sha256 fixado no workflow, sem `-enable-oci11` contra as políticas renderizadas do chart: as imagens da API e do Postgres fixadas no overlay do prod passaram e a `sha-9484d6d` foi negada em 14 a 18 s por run. O job `manifests` falha se `enable-oci11` ficar diferente de `"false"` em `policy-controller.yaml`, e em PR se o chart mudar sem subir a `version` do `Chart.yaml`; os dois passos ficaram vermelhos num commit que religou a flag e noutro que mexeu no `policies.yaml` sem o bump, e os dois commits foram revertidos.
- Webhook fora bloqueia todo pod novo no prod (`failurePolicy: Fail`).
- Sem internet, o webhook reiniciado sobe, mas nega até a imagem que já roda, porque busca o bundle no GHCR a cada verificação. Conexões abertas antes do corte mantiveram a verificação funcionando: o primeiro teste com a NetworkPolicy aplicada passou, e a falha só apareceu depois do restart do webhook.
- A CRD do chart e a da v0.15.1 foram comparadas campo a campo (94 caminhos em cada versão, sem diferença).
- Se o release do policy-controller for destruído, as CRDs e as políticas somem com ele, e com `no-match-policy: deny` todo pod novo do prod é negado. O Terraform não percebe, porque o release das políticas não muda. Depois de recriar o chart, é preciso rodar `terraform apply -replace=helm_release.image_policies`. Um `replace_triggered_by` resolveria isso, mas no teste ele recriou as políticas numa atualização *in-place* do chart, e isso abria uma janela em que nenhum pod novo do prod era admitido. Num bootstrap, a janela vai do chart subir até as políticas existirem.
- Duas réplicas do webhook, porque o PDB do chart exige uma disponível e com uma só o drain do nó travaria.
- A quebra de vidro é tirar o label do namespace. O Pod Security continua valendo.
- Com `failurePolicy: Fail` e só o prod com opt-in, o custo de uma falha do controller fica restrito ao prod. Os outros namespaces não passam pelo webhook.
- Histórico, superado pela [ADR 0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md): o primeiro padrão da política `postgres-official`, removida, era `index.docker.io/library/postgres:*` e não casou. O policy-controller compara a glob com `ref.Name()`, que descarta a tag quando há digest. O padrão precisava casar com a forma `index.docker.io/library/postgres@sha256:<digest>`. Uma referência só por tag passa se o digest que o webhook de mutação resolve antes da validação for o fixado. A regra da glob vale para qualquer política; hoje o Postgres usa a `postgres-provenance`, com o padrão `ghcr.io/<OWNER>/homelab-k8s/postgres@sha256:*`.

Reversão: tirar o label de opt-in do `k8s/overlays/prod/namespace.yaml` para desligar a verificação e destruir o release do policy-controller e o das políticas no Terraform.
