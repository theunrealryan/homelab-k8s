# Política de segurança

## Como reportar

Use o Private vulnerability reporting do GitHub: aba **Security** do repositório, depois **Report a vulnerability**. Não abra issue pública nem pull request com detalhes de uma vulnerabilidade.

## Escopo

Este é um homelab de portfólio, mantido por uma pessoa. Não há SLA de resposta nem de correção, e não há versões com suporte formal: só a branch `main` é mantida. Relatos são lidos e tratados por melhor esforço.

## Controles do projeto

- O contêiner da API roda como usuário não root (UID 10001) e o do Postgres como UID 999, os dois com `readOnlyRootFilesystem`.
- NetworkPolicy restringe o tráfego entre os pods.
- O CI escaneia com Trivy o digest que acabou de publicar no GHCR. Com vulnerabilidade HIGH ou CRITICAL que já tem correção, o job falha e a imagem fica sem atestado de proveniência, e o prod não a admite.
- O atestado de proveniência SLSA e um SBOM SPDX gerado pelo syft são assinados via Sigstore pelo workflow de CI e conferidos com `gh attestation verify`. O SBOM assinado fica no armazenamento de atestados do GitHub, fora do registry, para não pesar na verificação de admissão do prod. O SBOM do BuildKit também fica no registry, sem assinatura.
- No `tasks-prod`, as imagens da API e do Postgres só entram com esse atestado. O Postgres é uma imagem reconstruída a partir da oficial, sem o `gosu` nem a chave `ssl-cert-snakeoil`, construída pelo mesmo workflow.
- Actions do CI fixadas por SHA e dependências atualizadas pelo Dependabot.
- As dependências Python da API, diretas e transitivas, ficam fixadas com hash em `app/requirements.txt` (gerado a partir de `app/requirements.in`); o build usa `--require-hashes --no-deps`.
