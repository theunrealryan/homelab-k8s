# 0009. TLS com CA local do cert-manager na porta 8443

Status: Aceita

Data: 2026-12-13

## Contexto

A API respondia só em HTTP, em `127.0.0.1:8080`. Os hosts são `*.localhost`, então nenhuma CA pública emite certificado para eles. O load balancer do k3d publicava só a porta 80. Abrir outra porta exige `k3d node edit --port-add`, que recria o container do load balancer, ou recriar o cluster, que apaga os volumes. O e2e do CI sobe um K3s descartável com o overlay do dev e roda o smoke em HTTP.

## Decisão

- cert-manager pelo Terraform. Um chart local (`infra/terraform/charts/homelab-ca`) cria o ClusterIssuer autoassinado, a CA raiz e o ClusterIssuer `homelab-ca`. A CA vale 10 anos, com ECDSA P-256 e `rotationPolicy: Never`, e tem *name constraints* críticas para `localhost`, `127.0.0.0/8` e `::1`.
- Certificate de 90 dias por ambiente, renovado 30 dias antes do fim. Alerta quando faltam menos de 20 dias, o que só acontece se a renovação falhar.
- Porta `127.0.0.1:8443` adicionada com `k3d node edit --port-add` e registrada no `cluster/k3d.yaml`. O redirect leva a porta explícita, sem HSTS e com 302.
- O Ingress fica só no entrypoint `websecure`. O HTTP é atendido por um `IngressRoute` no entrypoint `web` que só redireciona. O `IngressRoute` referencia o Middleware pelo nome, sem o prefixo de namespace que a anotação do Ingress exige, e por isso o mesmo component serve dev e prod.
- O TLS fica num component do Kustomize. O e2e remove a linha do component no overlay do dev e continua em HTTP, sem cert-manager.

## Alternativas

- CA pública: não é possível, porque nenhuma CA pública emite certificado para `*.localhost`.
- Recriar o cluster para abrir a porta: não adotado porque apaga os volumes. O `k3d node edit --port-add` recria só o container do load balancer.
- Manter só HTTP: era o estado anterior, e o e2e do CI continua nele, sem cert-manager.

## Consequências

- O cert-manager emitiu, pela mesma CA, um certificado para `nc-test.example.com`, fora da constraint. O `openssl verify` recusou com `permitted subtree violation`. A proteção vale no cliente que valida a cadeia, não na emissão.
- A renovação forçada pela condição `Issuing` levou a revisão de 1 para 2, e o Traefik passou a servir o serial novo em menos de 15 s, sem falha no smoke.
- O `k3d node edit` deixou o prod sem resposta por cerca de 7 s (15 de 169 requisições).
- O curl com Schannel, no Git Bash do Windows, recusa a CA local por falta de CRL, e o `smoke.sh` passa `--ssl-revoke-best-effort`.
- O ServiceMonitor padrão do chart troca o label `namespace` da métrica de expiração pelo do cert-manager. Com `honorLabels: true`, o alerta mostra o namespace do certificado.
- Quem usa o navegador precisa instalar a CA no repositório do sistema ou do usuário (no Windows, `certutil -user`; os outros sistemas estão em [TLS](../entrega.md#tls)). O Firefox tem repositório próprio e, desde a versão 120, também aceita por padrão as CAs instaladas no Windows e no macOS.
- O Grafana continua em HTTP.
- O chart do cert-manager roda o Job `startupapicheck` como hook `post-install`, e o Helm só conclui o release depois que ele passa. O release da CA depende desse, então não cria Issuer antes de o webhook responder.
- No prod, o Certificate está na sync wave -1 e o Ingress na 0, para o Argo esperar o certificado ficar pronto antes de trocar o Ingress para HTTPS.
- O redirect do HTTP referencia o mesmo Middleware de rate limit do Ingress, então segue a mesma configuração.
- No prod, o primeiro sync com TLS falhou com `unable to resolve parseableType for GroupVersionKind: cert-manager.io/v1, Kind=Certificate`. O server-side diff do Argo usa os schemas que o controller carregou ao subir, e as CRDs do cert-manager vieram depois. Bastou reiniciar o `argocd-application-controller` e sincronizar de novo. O Certificate da wave -1 tinha sido criado na primeira tentativa, e o prod continuou em HTTP sem queda.
- No segundo sync, uma sonda que segue o redirect com a CA fez 144 requisições, e 5 voltaram 404 por cerca de 2 s. O Ingress saiu do entrypoint `web` antes de o `IngressRoute` de redirect existir, porque os dois estavam na mesma wave. Depois disso, smoke em HTTPS ok, HTTP com 302, e `kubectl diff` vazio no prod.

Reversão: mudar a sonda do prod (`infra/terraform/probe.tf` e `files/blackbox.yml`) para HTTP, porque ela valida o certificado com essa CA; remover a linha do component `tls` do overlay, como o e2e já faz no dev, e destruir os releases do cert-manager e da CA no Terraform.
