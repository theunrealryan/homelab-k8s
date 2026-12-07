# Política de segurança

## Como reportar

Use o Private vulnerability reporting do GitHub: aba **Security** do repositório, depois **Report a vulnerability**. Não abra issue pública nem pull request com detalhes de uma vulnerabilidade.

## Escopo

Este é um homelab de portfólio, mantido por uma pessoa. Não há SLA de resposta nem de correção, e não há versões com suporte formal: só a branch `main` é mantida. Relatos são lidos e tratados por melhor esforço.

## Controles do projeto

- Contêiner roda como usuário não root (UID 10001) com `readOnlyRootFilesystem`.
- NetworkPolicy restringe o tráfego entre os pods.
- A imagem é escaneada com Trivy antes do push (falha com vulnerabilidades HIGH ou CRITICAL que já têm correção).
- A imagem publicada tem SBOM e proveniência de build atestada e assinada.
- Actions do CI fixadas por SHA e dependências atualizadas pelo Dependabot.
