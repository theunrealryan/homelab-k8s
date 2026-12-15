# 0010. Verificação de proveniência da imagem no prod

Status: Aceita

Data: 2026-12-14

> Atualizada depois: a política do Postgres passou a fixar o digest exato (`library/postgres@sha256:64c8…`), e o job `manifests` do CI falha se ele divergir do StatefulSet e do serviço do CI. As linhas abaixo sobre o Postgres, em Decisão, Alternativas e Consequências, descrevem a primeira versão: nela, a política aceitava qualquer digest de `library/postgres`, e fixar o digest exato era a alternativa recusada.

## Contexto

O CI publica a imagem da API no GHCR com proveniência SLSA assinada pelo Sigstore, e a promoção do prod confere essa proveniência com `gh attestation verify` antes do PR. Nada no cluster impedia rodar no `tasks-prod` uma imagem sem essa origem. Por exemplo, um `kubectl set image` ou uma imagem local importada no k3d.

## Decisão

- policy-controller do Sigstore pelo Terraform, chart 0.10.8. O chart traz a v0.13.1, e a imagem foi trocada pela v0.15.1, fixada por digest, porque a descoberta por *referrers* do OCI 1.1 só existe a partir da v0.14.
- Opt-in por label só no `tasks-prod`. Antes do PR, o dev roda a `tasks-api:dev`, importada localmente e sem atestado.
- `ClusterImagePolicy` keyless com `signatureFormat: bundle`: identidade do Fulcio para `.github/workflows/ci.yml@refs/heads/main` deste repositório e atestado com `predicateType` `https://slsa.dev/provenance/v1`. O Postgres oficial passa por política estática, desde que referenciado por digest. `no-match-policy: deny`.
- `enable-oci11: "true"`, porque o `actions/attest` grava o bundle na tag de fallback `sha256-<digest>` e não na tag `.att` do cosign.
- As políticas ficam num chart local (`infra/terraform/charts/image-policies`) aplicado depois do chart, que cria as CRDs.
- O label fica no `namespace.yaml` do prod, fora do Argo CD, e o CI confere que ele existe.

## Alternativas

- Manter só o `gh attestation verify` na promoção: não impedia rodar no `tasks-prod` uma imagem sem essa origem, como um `kubectl set image` ou uma imagem local importada no k3d.
- Fixar o digest exato do Postgres na política: não adotado porque duplicaria o valor do StatefulSet e travaria o upgrade de versão.
- `replace_triggered_by` no release das políticas: não adotado porque, no teste, recriou as políticas numa atualização *in-place* do chart e abriu uma janela em que nenhum pod novo do prod era admitido.

## Consequências

- O primeiro padrão para o Postgres (`index.docker.io/library/postgres:*`) não casou. O policy-controller compara a glob com `ref.Name()`, que descarta a tag quando há digest. O padrão ficou `index.docker.io/library/postgres@sha256:*`. Uma referência só por tag passa porque o webhook de mutação resolve o digest antes da validação.
- A imagem do prod foi admitida, e foi negada quando a identidade exigida mudou para outra branch. Uma imagem antiga do CI, de antes do `push-to-registry`, foi negada por não ter bundle no registry.
- Webhook fora bloqueia todo pod novo no prod (`failurePolicy: Fail`).
- Sem internet, o webhook reiniciado sobe, mas nega até a imagem que já roda, porque busca o bundle no GHCR a cada verificação. Conexões abertas antes do corte mantiveram a verificação funcionando: o primeiro teste com a NetworkPolicy aplicada passou, e a falha só apareceu depois do restart do webhook.
- A CRD do chart e a da v0.15.1 foram comparadas campo a campo (94 caminhos em cada versão, sem diferença).
- Se o release do policy-controller for destruído, as CRDs e as políticas somem com ele, e com `no-match-policy: deny` todo pod novo do prod é negado. O Terraform não percebe, porque o release das políticas não muda. Depois de recriar o chart, é preciso rodar `terraform apply -replace=helm_release.image_policies`. Um `replace_triggered_by` resolveria isso, mas no teste ele recriou as políticas numa atualização *in-place* do chart, e isso abria uma janela em que nenhum pod novo do prod era admitido. Num bootstrap, a janela vai do chart subir até as políticas existirem.
- A política do Postgres aceita qualquer digest de `library/postgres`. Fixar o digest exato duplicaria o valor do StatefulSet e travaria o upgrade de versão.
- Duas réplicas do webhook, porque o PDB do chart exige uma disponível e com uma só o drain do nó travaria.
- A quebra de vidro é tirar o label do namespace. O Pod Security continua valendo.
- Com `failurePolicy: Fail` e só o prod com opt-in, o custo de uma falha do controller fica restrito ao prod. Os outros namespaces não passam pelo webhook.

Reversão: tirar o label de opt-in do `k8s/overlays/prod/namespace.yaml` para desligar a verificação e destruir o release do policy-controller e o das políticas no Terraform.
