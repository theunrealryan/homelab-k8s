# Segurança e CI

[Voltar ao README](../README.md)

## Segurança

| Camada | Controle |
| --- | --- |
| Rede do host | O load balancer do k3d e a API do Kubernetes escutam só em `127.0.0.1` |
| Transporte | HTTPS na API com certificado de 90 dias de uma CA local restrita a `localhost` e `127.0.0.0/8`; HTTP redireciona para HTTPS ([TLS](entrega.md#tls)) |
| Pods | Pod Security Standard `restricted` nos dois namespaces da aplicação; containers sem root, sem capabilities, com `seccomp` `RuntimeDefault` e sistema de arquivos raiz somente leitura (API e Postgres); sem token de ServiceAccount montado |
| Pods da plataforma | `enforce` do Pod Security por namespace, no Terraform: `restricted` em `argocd`, `cert-manager`, `cosign-system` e `monitoring`, e `privileged` só em `node-exporter`. O chart do policy-controller 0.10.8 não define `runAsNonRoot` nem `seccomp` por padrão, então os values preenchem os dois. [Detalhes](#pods-da-plataforma) |
| Rede do cluster | Entrada e saída bloqueadas por padrão nos namespaces da aplicação e em `argocd`, `cert-manager`, `cosign-system` e `monitoring`, com as aberturas listadas no detalhe. A API recebe do Traefik e do Prometheus e só sai para o Postgres e o DNS. Nesses quatro da plataforma, só o `argocd-repo-server` e o webhook do policy-controller saem para a internet, pela 443. O `kube-system` não tem NetworkPolicy. [Detalhes](#rede-do-cluster) |
| Entrada | *Rate limit* no Traefik (`Middleware` `tasks-api-ratelimit`): média de 400 req/s com *burst* de 200 por host; o excedente recebe 429. O limite corta uma enxurrada, mas não mantém o SLO de latência. O Traefik só repassa a requisição depois de receber o corpo inteiro (`tasks-api-buffering`, até 32 KiB). [Detalhes](#entrada) |
| Banco | A API conecta com o papel `tasks_app`, sem superuser e só com DML nas tabelas do `public`: `SELECT`, `INSERT`, `UPDATE` e `DELETE`, sem `CREATE` no schema e sem permissão de escrita em `schema_migrations`. O initContainer `migrate` conecta com o papel `tasks`, dono do banco e das tabelas ([ADR 0018](adr/0018-api-com-papel-so-dml.md)) |
| Aplicação | SQL parametrizado, validação de entrada, limite de 16 KiB por requisição, erros de banco viram 503 sem detalhe interno, métricas fora do Ingress |
| Segredos | Nenhuma senha no Git nem no state do Terraform (campos *write-only*); Secrets cifrados no datastore do K3s (`--secrets-encryption`). As ServiceAccounts do Alloy, do Grafana, do Loki e do kube-state-metrics tiveram a leitura de Secrets cortada, o Argo CD só lê os do `argocd`, e o Traefik só os dos namespaces que ele roteia e os do `kube-system`; cert-manager e outros componentes continuam lendo Secrets em todo o cluster. O gitleaks não achou segredo em 15/12/2026. [Detalhes](#segredos) |
| Auditoria | A API do Kubernetes registra cada chamada que lê ou escreve Secrets e quem abriu `exec`, `attach` ou `port-forward` num pod ou emitiu token de ServiceAccount, sem o conteúdo. Uma leitura por `list` ou `watch` não diz quais Secrets voltaram. O log fica no nó do server. [Detalhes](#audit-log-da-api) |
| Imagem | No `tasks-prod`, a API e o Postgres só entram com a proveniência do CI deste repositório ([Verificação de imagem](entrega.md#verificação-de-imagem)). As imagens da plataforma ficam fora dessa política de admissão. A base é fixada por digest, e as dependências Python têm hash. [Detalhes](#imagem) |
| Repositório | Actions fixadas por SHA; `GITHUB_TOKEN` só leitura, com exceções nos jobs de imagem e atestado; Dependabot e `renovate.json` com 3 dias de espera (o app do Renovate ainda não está instalado); CodeQL pelo *default setup*; secret scanning com push protection e `main` protegida. [Detalhes](#repositório) |

Para verificar a origem de uma imagem publicada:

```bash
gh attestation verify oci://ghcr.io/theunrealryan/homelab-k8s/tasks-api:sha-<SHA> -R theunrealryan/homelab-k8s \
  --signer-workflow theunrealryan/homelab-k8s/.github/workflows/ci.yml --source-ref refs/heads/main
```

Limites conhecidos: a API não tem autenticação, e o Grafana continua em HTTP. A conexão da API com o Postgres não usa TLS: o Postgres roda com `ssl` em `off`, e as conexões do papel `tasks_app` aparecem sem SSL no `pg_stat_ssl`. Pela NetworkPolicy, só a API e o job de backup do mesmo namespace chegam na porta do Postgres. A API conecta como `tasks_app` (`PGUSER` e `PGPASSWORD` do Secret `postgres-api` no container `api`, em `k8s/base/api-deployment.yaml`), e o initContainer `migrate` como `tasks`, dono do banco (`PGUSER=tasks` no ConfigMap e `PGPASSWORD` do Secret `postgres`; `CREATE DATABASE tasks OWNER tasks` em `k8s/base/postgres-initdb.sh`). Quem executa código na API não tem DDL, mas o `migrate` e o superusuário continuam com ele. As senhas chegam aos containers como variáveis de ambiente vindas dos Secrets `postgres`, `postgres-api` e `postgres-backup` (papel `backup`, no CronJob); no container do Postgres, isso inclui a do superusuário. Como reportar uma vulnerabilidade está em [SECURITY.md](../SECURITY.md).

### Pods da plataforma

`enforce` do Pod Security por namespace, no Terraform: `restricted` em `argocd`, `cert-manager`, `cosign-system` e `monitoring`. O chart do policy-controller 0.10.8 não define `runAsNonRoot` nem `seccomp` por padrão, então os values preenchem os dois no webhook e no job de limpeza de leases. A imagem do job, `cgr.dev/chainguard/kubectl:latest-dev` no chart, fica fixada por digest, como a do webhook.

- Antes de subir o `enforce`, o `kubectl label --dry-run=server` não listou nenhum pod em violação, e as imagens do prod continuaram sendo verificadas (assinada admitida, sem política recusada).
- `privileged` só no namespace `node-exporter`, que tem apenas o DaemonSet do node-exporter, porque ele usa rede, PID e diretórios do host (com `warn` e `audit` em `baseline`).

O Alloy roda sem root e sem capabilities, e lê os logs pela API do Kubernetes, sem diretório do host. A raiz do sistema de arquivos dele é só leitura; as posições de leitura dos logs ficam num `emptyDir` em `/tmp/alloy` e sobrevivem a um restart do container, não à troca do pod.

O node-exporter usa a rede do nó, onde NetworkPolicy não se aplica; a porta 9100 dele fica aberta na rede do nó. Ele também vê o `/proc` do host, e por ele um processo lê os arquivos de outro que tenha os mesmos UID e GID, inclusive o token da ServiceAccount. O padrão do chart, 65534 nos dois, é também o do prometheus-operator, que escreve Secrets no cluster todo. Por isso o node-exporter roda com UID e GID 65531, só dele, e o `tests/controls/run.sh` reprova outro pod que declare esse UID.

Conferido com dry-run no servidor dos templates dos charts, hooks incluídos, e com o restart de um Deployment de cada namespace.

### Rede do cluster

O bloqueio por padrão vale para os seis namespaces citados aqui. `kube-system` (Traefik, CoreDNS, metrics-server e local-path), `node-exporter` e `default` não têm NetworkPolicy. A saída dos pods deles só para no bloqueio de entrada do destino.

Entrada e saída bloqueadas por padrão nos namespaces da aplicação. A API recebe do Traefik e do Prometheus e só sai para o Postgres e o DNS; o Postgres só recebe da API e do job de backup, que só sai para o Postgres e o DNS. No `monitoring`, Loki, Prometheus e Grafana só aceitam os pods que precisam deles.

Em `argocd`, `cert-manager`, `cosign-system` e `monitoring`, a entrada é bloqueada por padrão (`infra/terraform/platform-netpol.tf`). Ficam abertas:

- a porta dos webhooks de admissão (10250 do cert-manager, 8443 do policy-controller, 10250 do Prometheus Operator), que o kube-apiserver chama pela rede do nó;
- a de métricas do cert-manager e a 9090 do policy-controller, só para o Prometheus; no `monitoring`, o Alloy e a sonda do prod também só recebem do Prometheus (políticas `alloy` e `blackbox-exporter`, de `local.monitoring_policies`);
- no Argo CD, as políticas do chart entre controller, repo-server e redis, com métricas só a partir do `monitoring`.

O `argocd-server` não recebe de nenhum pod; a UI abre por `port-forward`, que entra pelo kubelet.

A saída também é bloqueada por padrão nesses quatro namespaces. Todo pod fala com o DNS, com o API server (porta 6443 na rede dos nós, fixada pelo `subnet` do `cluster/k3d.yaml`) e com os pods do próprio namespace. Só o `argocd-repo-server` e o webhook do policy-controller saem para a internet, e só pela 443; a regra é por IP, então vale para qualquer endereço público nessa porta, e exclui as faixas privadas, CGNAT e link-local. O Prometheus alcança pods de qualquer namespace e as portas 9100 e 10250 dos nós; o que limita as portas é a entrada bloqueada nos namespaces de destino. A [sonda do prod](observabilidade.md#sonda-do-prod) alcança também o Traefik no `kube-system`, só na 8443, a porta do pod atrás da 443 do Service. O Grafana, o Loki e o Alloy ficaram sem saída para a internet, então o envio de estatísticas, a checagem de atualização e os plugins pré-instalados do Grafana estão desligados nos values.

Uma `precondition` no Terraform falha o plan se algum IP de nó ficar fora do `node_cidr`.

Em 14/12/2026, depois de reiniciar todos os pods da plataforma: 29 de 29 targets `up`, refresh do Argo sem erro, imagem assinada admitida, imagem sem política recusada e 284 linhas no Loki em 2 min. Do `argocd-server`, o GitHub na 443 e o Postgres do prod ficam bloqueados; o repo-server não sai pela 22.

O job `from-scratch` confere estes bloqueios no cluster recém-criado, com `tests/controls/run.sh`. Antes e depois deles, um pod autorizado conecta no mesmo IP e porta, menos no caso da sonda:

| Destino | Quem fica bloqueado | Quem conecta |
| --- | --- | --- |
| Postgres do `tasks-prod` | Pod no `default` com o label da API; API do `tasks-dev` | API do `tasks-prod` |
| API do Kubernetes | API do `tasks-prod`; pod com outro label no `tasks-dev` | Pod no `default` |
| Loki (3100) e Prometheus (9090) | Pod no `default` | Pod no `monitoring` com o label do Grafana |
| Redis do Argo CD (6379) | Pod no `default` | Pod no `argocd` com os labels do `argocd-application-controller` |
| `github.com` (443) | Pod sem label no `monitoring` | Pod no `argocd` com o label do repo-server |
| Traefik (443) | Pod sem label no `monitoring` | Pod no `default` |
| Sonda do prod (9115) | Pod no `monitoring` com o label do Grafana | O Prometheus, que a coleta ([ensaio](observabilidade.md#sonda-do-prod)) |

O `terraform test` fixa quem sai para a internet: os seletores, a porta e as faixas excluídas do `platform-internet-egress.tf`. Fixa também que a sonda só sai do `monitoring` para o Traefik e só monta o `ca.crt` do Secret `blackbox-exporter-ca`.

### Entrada

*Rate limit* no Traefik (`Middleware` `tasks-api-ratelimit`): média de 400 req/s com *burst* de 200 por host; o excedente recebe 429. O load balancer do k3d repassa a conexão em L4 e esconde o IP do cliente, então o limite vale para o tráfego somado de cada ambiente e não segura um cliente que varie o `Host` (maiúsculas ou porta abrem outro balde).

Em 3 rodadas de 10 s a 800 req/s no dev, passaram 4.197, 4.201 e 4.193 requisições (400 × 10 + 200) e o resto voltou 429; a 300 req/s, a taxa do teste de HPA, nenhum 429 em 3 rodadas.

O valor fica acima do que o prod mostrou aguentar dentro da meta: a 300 req/s, abaixo dele, o p99 do k6 já passou de 300 ms em 3 de 5 rodadas em 14/12 e em 1 de 5 em 20/12 ([HPA sob carga](medicoes.md#hpa-sob-carga)). A latência entre 300 e 800 req/s não foi medida no cluster; em contêineres, sem Traefik, duas réplicas atenderam 500 ([Capacidade por réplica](medicoes.md#capacidade-por-réplica)). O limite corta uma enxurrada, mas não mantém o SLO de latência.

O rate limit conta requisições, não o tempo que cada uma leva. A API tem 1 worker com 4 threads, e sem buffering o Traefik repassa o corpo enquanto ele chega: 4 `POST` que anunciam 100 bytes e mandam 1 prendem as 4 threads, e `/tasks` e `/ready` ficam sem resposta por 60 s, até o `readTimeout` do Traefik. O `Middleware` `tasks-api-buffering` lê o corpo inteiro antes de abrir a requisição para a API. Medido em Docker com a imagem do prod, no Traefik 3.6.13 e no 3.8.1:

| Situação | Sem buffering | Com buffering |
| --- | --- | --- |
| 8 corpos incompletos, com `Content-Length` ou em blocos (*chunked*), ou 8 streams numa conexão HTTP/2 | `/tasks` passa de 3 s | `/tasks` em até 0,07 s |
| 200 conexões com o cabeçalho pela metade | `/tasks` em 0,01 s | igual; o Traefik só procura a API com o cabeçalho completo e encerra com 400 aos 60 s |
| Corpo de 16 KiB a 32 KiB com `Content-Length` | 413 da API, em JSON | igual |
| Corpo em blocos acima de 16 KiB (medido à parte, em 26/12/2026, só no 3.6.13) | 413 da API, em JSON; 502 em 1 de 150 com 1 MB e em 3 de 150 com 5 MB | 413 |
| Corpo acima de 32 KiB com `Content-Length` | 413 da API, em JSON; na medição de 26/12, 502 em 9 de 150 com 1 MB e em 36 de 150 com 5 MB | 413 do Traefik, em texto |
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

Conferido com `kubectl auth can-i get secrets` e `list secrets` nos namespaces `tasks-prod`, `cert-manager`, `argocd` e `monitoring`: `no` para os quatro; para o Alloy, `no` também em `nodes`, `nodes/metrics`, `nodes/proxy` e `/metrics`. O `tests/controls/run.sh` consulta `get`, `list` e `watch` de Secrets a cada `from-scratch`: `no` nesses namespaces para os quatro, o Prometheus e o Alertmanager, e `yes` para o cert-manager, o controle positivo. Também confere que o K3s responde `Encryption Status: Enabled`.

O controller e o server do Argo CD leem os Secrets do `argocd` e não os do `tasks-prod`, do `cert-manager` e do `monitoring`, na mesma consulta. Os dois ainda chegam ao Secret do Postgres por um caminho indireto: quem comprometer o controller pode criar no `tasks-prod` um Deployment com a imagem atestada e montar o Secret nele; quem comprometer o server pode alterar o Deployment que já existe e ler o valor pelo log.

O Traefik lê Secrets só em `tasks-dev`, `tasks-prod`, `monitoring` e `kube-system`, por Roles do chart (`rbac.namespaced`, em `infra/terraform/traefik.tf`); a mesma consulta dá `no` para ele em `argocd` e `cert-manager`. No `tasks-prod` ele precisa do certificado TLS, e a Role vale para o namespace todo: o Traefik ainda lê os Secrets do Postgres e, no `monitoring`, a senha do Grafana. Um Ingress ou IngressRoute em outro namespace só é servido depois de o namespace entrar em `traefik_routed_namespaces`.

O modo por namespace do chart tem dois efeitos que o Terraform desfaz, porque os três Ingress param sem isso:

- o chart desliga a leitura de recursos de cluster, e sem ela o Traefik ignora todo Ingress com `ingressClassName`. O `additionalArguments` religa essa leitura para os Ingress, e a ClusterRole `traefik-ingress-classes` libera só `ingressclasses` e `nodes`;
- o Traefik só publica o endereço no status do Ingress se vigiar o namespace do próprio Service, por isso o `kube-system` está na lista dos Ingress. O Argo CD espera esse status para dar o Ingress como `Healthy`.

Continuam lendo Secrets em todo o cluster os componentes que dependem deles:

- cert-manager (certificados TLS);
- prometheus-operator (configuração do Prometheus e do Alertmanager), que também cria, altera e apaga Secrets, ConfigMaps e StatefulSets em todos os namespaces, pela ClusterRole do chart;
- policy-controller (só `get`);
- os controladores do próprio Kubernetes;
- as ServiceAccounts do helm-controller do K3s que instalam o Traefik, com `cluster-admin`.

Em 15/12/2026, o gitleaks 8.30.1 varreu as branches do repositório, 217 commits sem contar os merges (142 na `main`), e não achou segredo.

### Audit log da API

O kube-apiserver grava uma linha JSON por chamada, no nível `Metadata`: horário, usuário, verbo, objeto, origem e resultado. A política, em `cluster/audit-policy.yaml`, cobre leitura e escrita de Secrets e as chamadas de `exec`, `attach` e `port-forward` em pods e a emissão de token de ServiceAccount. O resto fica em `None`. O `cluster/k3d.yaml` copia a política para o server e liga o log na criação do cluster, então um cluster que já existe só passa a ter o log depois de recriado.

Para ver só o que veio do host (`kubectl`, Terraform e scripts):

```bash
docker exec k3d-homelab-server-0 sh -c 'cat /var/lib/rancher/k3s/server/logs/audit*.log' |
  jq -r 'select(.stage == "ResponseComplete" and .user.username == "system:admin") | [.requestReceivedTimestamp, .verb, .objectRef.namespace, .objectRef.resource, .objectRef.subresource, .objectRef.name, .responseStatus.code] | @tsv'
```

Sem o filtro de usuário aparecem também os nós, os controladores e as ServiceAccounts. Nenhum foi excluído da política: num runner do CI, com o ambiente de pé e sem carga por 15 min, o log cresceu no ritmo de 0,6 MB por hora, e os componentes do Kubernetes e do K3s foram 17% disso. Durante a subida do zero, o ritmo foi de 9,6 MB por hora ([run 51867847373](https://github.com/theunrealryan/homelab-k8s/actions/runs/51867847373)). A emissão de tokens, que o kubelet pede para cada pod, entrou depois dessa medição e somou 21 linhas e 22 KB em 75 min sem carga ([run 51898814165](https://github.com/theunrealryan/homelab-k8s/actions/runs/51898814165)).

A rotação é aos 100 MB, com até 10 arquivos antigos por no máximo 30 dias, os valores do [guia de hardening do K3s](https://docs.k3s.io/security/hardening-guide). O teto fica perto de 1,1 GB. O diretório tem modo 700 e o arquivo, 600.

O que ele não cobre:

- O log fica no mesmo nó que ele audita e não vai para o Loki. Quem tem root no nó, ou acesso ao Docker do host, lê, altera e apaga. Recriar o cluster também apaga.
- `list` e `watch` geram linha com o usuário e o escopo da consulta, sem o nome dos Secrets devolvidos. Traefik, cert-manager, prometheus-operator e Argo CD acompanham os Secrets assim; dessas leituras o log mostra quem e onde, não quais.
- Tudo que vem do host entra como `system:admin`: o log não diz se foi uma pessoa, o Terraform ou um script.
- Um pod que recebe o Secret como variável ou volume não gera linha com o nome do pod: quem lê é o kubelet, que aparece como `system:node:<nó>`.
- O container criado pelo `kubectl debug`, o acesso ao kubelet por `nodes/proxy` e o `crictl` dentro do nó não geram linha.
- O comando passado no `exec` entra no log, dentro do `requestURI`. Uma senha escrita na linha de comando ficaria gravada; os scripts deste repositório passam as senhas pela entrada padrão.

Sem uma política válida o kube-apiserver não sobe. Se o arquivo faltar no repositório, o `k3d cluster create` recusa antes de criar qualquer container. Se sumir de dentro do nó, a API fica fora até ele voltar para `/etc/rancher/k3s/audit-policy.yaml` e o container do server ser reiniciado.

Com um erro dentro do arquivo, o k3d espera até o `timeout` de 5 min do `cluster/k3d.yaml`, apaga o que criou e sai com erro, e o `bootstrap.sh` para ali. No CI a criação inteira leva de 16 a 29 s. A mensagem do k3d não cita a política, e o container é apagado junto com o log, então o motivo tem que ser lido durante a espera:

```bash
docker logs k3d-homelab-server-0 2>&1 | grep 'loading audit policy file'
```

A linha diz a regra e o campo errados. Corrija o arquivo e rode o `bootstrap.sh` de novo; não sobra cluster para apagar.

O `tests/audit/run.sh` confere o log a cada `from-scratch`, com um pod, um Secret e uma ServiceAccount descartáveis: criar, trocar, alterar e ler o Secret, abrir `exec`, `attach` e `port-forward` no pod e emitir um token aparecem com usuário e nome. O valor do Secret e o token não aparecem, toda linha está no nível `Metadata` e a leitura de um ConfigMap não gera linha. Ele confere também os argumentos do kube-apiserver e as permissões.

### Imagem

No `tasks-prod`, a API e o Postgres só entram com a proveniência do CI deste repositório ([Verificação de imagem](entrega.md#verificação-de-imagem)). O `tests/controls/run.sh` confere isso no webhook do cluster, com `--dry-run=server`: a imagem da API que roda no prod é admitida, e a `sha-9484d6d`, sem atestado, é negada pelo policy-controller como container e pela `deny-image-volumes` como volume. O `tests/controls/offline.sh` repete as duas com o cluster sem internet, e ambas são negadas; com a internet de volta, a primeira é admitida e a segunda é negada pela política.

Fora dos namespaces da API, as imagens da plataforma vêm quase todas pela versão do chart ou do K3s, que aponta para uma tag. O pacote do chart também vem só pela versão, sem hash conferido. O policy-controller, o `kubectl` dele, o alert sink e a sonda do prod são fixados por digest neste repositório. O Renovate proporia as atualizações, se o app estivesse instalado (hoje elas mudam à mão); uma tag reescrita no registry só entraria na próxima troca de pod, e a política de admissão não vale nesses namespaces. A imagem do nó, que roda todo o resto, é fixada por digest no `cluster/k3d.yaml`.

A base é fixada por digest. Em cima dela, o Dockerfile atualiza glibc, OpenSSL e zstd pelo apt, porque o digest atual do `python:3.13-slim` ainda traz as versões com CVE; isso deixa o build dependente do espelho do Debian. A linha sai no PR do Dependabot que trouxer um digest da base com essas versões, conferido com o Trivy na base. Dependências Python diretas e transitivas com hash em `app/requirements.txt`, gerado pelo `pip-compile` e instalado com `--require-hashes --no-deps`; sem pip no runtime.

O Postgres é a imagem oficial fixada por digest em `images/postgres/Dockerfile`, sem o `gosu` (30 HIGH e 1 CRITICAL na stdlib do Go; Trivy 0.77.0, 20/12/2026) nem a chave `ssl-cert-snakeoil`, e passa pelo mesmo scan, SBOM e atestado ([ADR 0016](adr/0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md)).

O Trivy escaneia o digest depois do push; com vulnerabilidade HIGH ou CRITICAL que tenha correção, a imagem fica no GHCR sem atestado e o prod a recusa. A proveniência SLSA e um SBOM SPDX gerado pelo syft a partir do digest publicado são atestados e assinados via Sigstore pelo mesmo workflow, e o CI confere os dois com `gh attestation verify`. A proveniência vai para o GHCR, onde o policy-controller a lê; o SBOM fica no armazenamento de atestados do GitHub; o SBOM do BuildKit também fica no registry, sem assinatura.

### Repositório

- Actions fixadas por SHA.
- `GITHUB_TOKEN` só leitura, menos no `image` (`packages: write`) e no `attest` (`packages: write`, `id-token: write`, `attestations: write`), e nos equivalentes `postgres-image` e `postgres-attest`.
- Dependabot para pip, o Dockerfile da API e o do Postgres, Actions e providers, com 3 dias de espera (`cooldown`) antes de propor uma versão nova. Ele também lê os manifestos em `k8s/base`, mas hoje não atualiza nenhuma imagem de lá: a da API está sem tag e a do Postgres está em `ignore`.
- `renovate.json` para o que ele não vê (versões no `env` dos workflows, charts do Terraform, a imagem do K3s e as dos `tests/*/run.sh`), cada uma marcada com um comentário `# renovate:`, só com o gerenciador regex para não duplicar PRs, e com a mesma espera de 3 dias (`minimumReleaseAge`). Versões sem data de publicação, como as do quay.io, passam sem esperar (`timestamp-optional`); com o padrão, o Renovate nunca as proporia. Os dois regex foram conferidos em Python contra os arquivos (uma versão por comentário) e a config contra o schema do Renovate; o app do Renovate ainda não está instalado no repositório, e até lá essas versões sobem à mão. As duas imagens do Traefik em `tests/ingress/retry.sh` ficam fora do padrão e não teriam PR.
- CodeQL pelo *default setup* do GitHub, sem workflow no repositório.
- Secret scanning com push protection e `main` protegida.

## CI

O que cada job garante. Os passos exatos estão nos workflows, em [`.github/workflows`](../.github/workflows).

O `ci.yml` roda em todo PR e em push na `main`. As regras da `main` exigem `app`, `manifests`, `terraform` e `e2e`.

| Job | O que garante |
| --- | --- |
| `app` | pytest contra um Postgres de verdade, com 90% de cobertura de linhas no mínimo, fuzz do contrato OpenAPI, queda do banco e versão por ETag ([API](api.md#contrato)) |
| `manifests` | Overlays válidos nos schemas do Kubernetes e dos CRDs; a mesma imagem do Postgres, por digest, em todos os lugares que a usam; regras do Prometheus e health check do PVC no Argo CD com teste; scripts de backup, restore, pós-boot e promoção testados nas recusas, com `kubectl`, `docker` e `age` simulados; shellcheck; nenhum achado HIGH ou CRITICAL do Trivy em manifestos, Terraform e Dockerfiles, e nenhum segredo no repositório |
| `admission-policy` | A política de imagem aceita as imagens do prod, nega uma sem atestado e nega as do prod quando exige outra branch. Só quando a política, os values do policy-controller ou o `ci.yml` mudam |
| `terraform` | Formato, lockfile sem mudança, `validate` e `terraform test` com providers simulados: validação de variáveis e invariantes de segurança dos add-ons |
| `e2e` | Num k3d criado para o job, com o overlay dev: privilégios padrão do banco e smoke com a imagem promovida, upgrade sob carga para a imagem do commit e, já nela, queda do Postgres sob carga, conexões ociosas e corpos incompletos na entrada, e 30 s de carga, que reprova por erro ou iteração descartada, não por latência ([medições](medicoes.md#upgrade-e-queda-do-banco-no-e2e)) |
| `postgres-check` | A imagem do Postgres sem HIGH ou CRITICAL com correção e sem segredo, rodando como UID 999, sem `gosu` e sem a chave do `ssl-cert-snakeoil`; recusa de recuperar além de um segmento de WAL ausente ou truncado; e a [prova da cópia antes de recriar o cluster](runbooks/recriar-cluster.md#4-provar-que-a-cópia-tem-os-dados) |
| `image`, `sbom`, `attest` | Só na `main`: imagem da API publicada no GHCR, escaneada pelo digest e só então atestada ([Atestado](#atestado)) |
| `postgres-image`, `postgres-sbom`, `postgres-attest` | O mesmo para a imagem do Postgres |

Seis workflows rodam à parte:

| Workflow | O que garante | Quando |
| --- | --- | --- |
| `bootstrap` | O ambiente inteiro sobe do zero e os controles valem nele ([Subida do zero](#subida-do-zero)) | PR e push na `main` que mudam um caminho do filtro, sob demanda e segunda-feira às 09h17 UTC |
| `upgrade` | O Terraform do PR entra por cima da plataforma da `main`, no mesmo state, sem destruir recurso do Terraform nem mudar as linhas do dev e do prod ([Atualização no lugar](#atualização-no-lugar)) | PR que muda `infra/terraform/` ou o próprio ensaio, e sob demanda |
| `recreate` | Um cluster com dados é apagado e recriado na versão nova do K3s, e as linhas do dev e do prod voltam iguais ([ensaio](runbooks/recriar-cluster.md#ensaio)) | PR que muda o K3s, o Postgres da base ou um script do caminho, sob demanda e no dia 1 de cada mês às 09h37 UTC |
| `drills` | Um nó morre de cada vez sob carga, e o ensaio mede o que cai e o que volta ([medições](medicoes.md#perda-de-um-nó)) | PR que muda `tests/node-loss/`, o `k3d.yaml` (a versão do K3s traz a do Traefik), `traefik.tf`, `api-retry.yaml` ou o próprio `drills.yml`, sob demanda e no dia 1 de cada mês às 09h57 UTC |
| `kubeadm-drill` | O cluster kubeadm sobe em duas VMs, passa da 1.35 para a 1.36 sob sondas e volta de um snapshot depois de perder o etcd ([ensaio](runbooks/kubeadm.md#ensaio)) | PR que muda `cluster/kubeadm/` ou o próprio ensaio, e sob demanda |
| `rescan` | Vulnerabilidades novas nas imagens do overlay do prod, na do alert sink e na da sonda do prod, e patch do K3s ([Job rescan](#job-rescan)) | Segunda-feira às 10h23 UTC, sob demanda e PR que muda o próprio workflow ou o `k3s-patch.sh` |

Nenhum dos seis é check obrigatório da `main`. Os horários são os configurados: até 26/12/2026 nenhuma execução agendada tinha acontecido.

Os binários baixados no CI (k3d, k6, kubeconform, age e o tester do policy-controller) e o CRD do `ServiceMonitor` são conferidos por sha256. Os schemas do kubeconform vêm por git, de commits fixados; um CRD de grupo novo pede o nome do grupo na lista do passo.

### Exceções e limites

- As exceções do Trivy ficam em `.trivyignore.yaml`, com o motivo, presas a um arquivo e com validade até 14/06/2027: o `KSV-0109` no ConfigMap do initdb e o `KUBE-0002` no `platform-internet-egress.tf`. A exceção vale para o arquivo todo: outro ConfigMap com `PASSWORD` nos overlays também passaria até a validade. Outra saída para `0.0.0.0/0` naquele `.tf` passa no Trivy, mas reprova no `terraform test`.
- O tester da política roda sem cluster e lê o GHCR sem credencial: com o pacote privado, o `admission-policy` falha. A imagem sem atestado é negada por não ter bundle, qualquer que seja a identidade exigida; quem testa a identidade é a troca da branch e a comparação do `issuer` e do `subject` com os deste repositório.
- Num PR, o `from-scratch` testa o commit da branch, sem a `main` por baixo. O run do push testa o resultado do merge, que é o commit que o prod sincroniza.
- O `manifests` reprova se o `enable-oci11` do policy-controller for ligado: com ele, a v0.15.1 aceita como atestado um arquivo sem assinatura.
- Num PR, mudança num chart local (`infra/terraform/charts/`) sem subir a `version` do `Chart.yaml` dele reprova, porque o provider do Helm não aplicaria.
- O digest do Postgres muda à mão nos três arquivos que o usam, depois de publicado e atestado; o Dependabot só atualiza a base do Dockerfile. O PR que atualiza a base Python nasce vermelho até o `infra/terraform/variables.tf` receber o mesmo digest.

### Subida do zero

O job `from-scratch` roda o `bootstrap.sh` num runner vazio, com backup, restore, recuperação a um instante no dev e sync do prod ([Subir do zero](bootstrap.md#subir-do-zero)). No cluster de pé, roda:

- `tests/backup/placement.sh`: os dumps do prod ficam em outro nó que não o do banco;
- `tests/controls/run.sh`: bloqueios de rede, de imagem, de Pod Security, do papel da API no banco e de leitura de Secrets, cada grupo com um controle positivo, e o UID só do node-exporter;
- `tests/audit/run.sh`: o uso de um Secret e a entrada num pod aparecem no audit log da API, sem o valor do Secret, e a leitura de um ConfigMap não;
- `tests/ingress/routes.sh`: os três Ingress e os dois IngressRoute respondem, e cada Ingress tem no status o endereço do Traefik;
- `tests/ingress/access-log.sh`: um 503 do Traefik chega ao Loki com a rota, e uma resposta 200 rápida não é registrada;
- `tests/controls/offline.sh`: sem internet, o webhook sobe, o status do prod continua mudando e o prod não admite pod novo;
- `tests/signals/run.sh`: os seletores das regras e dos dashboards acham séries;
- `tests/probe/run.sh`: sem o Ingress do prod, o alerta da sonda dispara e nenhum de SLO reage ([Sonda do prod](observabilidade.md#sonda-do-prod));
- `tests/rotation/run.sh`: troca da senha da API no dev sob carga;
- `tests/rollback/run.sh`: o prod volta de um sync que quebra o Postgres e fica preso ([Voltar com um sync preso](entrega.md#voltar-com-um-sync-preso));
- `tests/reboot/run.sh`: os nós voltam em outra ordem com o mesmo IP.

Têm teste de bloqueio no cluster:

- os [caminhos de rede da tabela](#rede-do-cluster); as outras aberturas e bloqueios não têm;
- a admissão de imagem no `tasks-prod`, com e sem internet;
- o pod privilegiado em `tasks-dev`, `tasks-prod` e `monitoring`, negado pelo nível `restricted`. Em `argocd`, `cert-manager` e `cosign-system`, o `terraform test` confere só o label;
- o papel `tasks_app` no `tasks-dev`: sem `CREATE` no schema `public`, fora do papel `tasks`, sem `TRUNCATE` em `tasks` e sem `INSERT` em `schema_migrations`;
- a leitura de Secrets por Alloy, Grafana, Loki, kube-state-metrics, Prometheus, Alertmanager, Traefik e pelo controller e o server do Argo CD.

O resultado, com as linhas que o comprovam, aparece no resumo de cada run do [`bootstrap`](https://github.com/theunrealryan/homelab-k8s/actions/workflows/bootstrap.yml?query=branch%3Amain) em que o `from-scratch` roda; o GitHub só mostra o resumo a quem está logado.

### Atualização no lugar

O `tests/upgrade/run.sh` sobe a `main` com o `bootstrap.sh` dela, grava três tarefas pela API no dev e no prod e aplica o `infra/terraform` do PR sobre o mesmo state. O PR entra já com o merge na `main`, para o plano não desfazer o que ela ganhou depois da branch; no disparo manual, entra a branch como está, sobre o ponto em que saiu da `main`. O `k8s/` do PR não entra: o dev e o prod ficam com o da `main`, então um PR que muda os dois lados pode reprovar por depender do manifesto novo. Se o `infra/terraform` é igual nos dois lados, termina sem subir o cluster.

Reprova se:

- o plano destrói ou recria algum recurso do Terraform, mesmo de propósito. Nesse caso nada é aplicado, e quem revisa decide como fazer a troca no cluster. Um objeto que some de dentro de um chart aparece só como `update` do release e não reprova;
- o `apply` falha ou o segundo plano não vem vazio;
- depois de um refresh, o Argo CD não consegue comparar o `tasks-prod` (`ComparisonError`), ou um alerta de teste não chega ao `alert-sink`;
- o `post-reboot.sh` não sai com 0 em 20 tentativas, ou falha o `tests/controls/run.sh`, o `tests/ingress/routes.sh` ou o `smoke.sh` do dev ou do prod;
- as linhas de `tasks` mudam no dev ou no prod.

Uma sonda pede `/ready` do prod a cada segundo, da troca ao fim das conferências, e o resumo do run traz em quantos segundos não veio 200. Esse número não reprova, e não sai quando o `apply` falha. Do plano, o log mostra só a ação e o endereço de cada recurso.

O Helm não atualiza as CRDs da pasta `crds/` de um chart. Quando a versão muda, o ensaio aplica antes as do chart novo, com `kubectl apply --server-side --force-conflicts`. Vale para o kube-prometheus-stack e para o Alloy (`podlogs.monitoring.grafana.com`). As do chart do Loki são do rollout-operator, desligado aqui, e o ensaio pula CRDs que o cluster não tem. O Argo CD, o cert-manager e o policy-controller não usam essa pasta.

### Atestado

O `attest` só roda depois de o scan do digest publicado passar. Uma imagem reprovada fica no GHCR sem atestado, e o policy-controller do prod a recusa. A identidade OIDC desse job é a que a política aceita, por isso só rodam nele actions do próprio GitHub e ferramentas do runner; o SBOM é gerado em outro job e chega como artefato.

O build não usa o cache do Actions. O conteúdo do cache não é assinado, qualquer job da `main` grava nele, e uma camada vinda dali entraria na imagem atestada sem o `RUN` rodar de novo.

### Job rescan

O Trivy olha cada imagem que o overlay do prod fixa, a do alert sink e a da sonda do prod, que rodam no `monitoring`. Achado HIGH ou CRITICAL com correção reprova o job se a imagem é deste repositório; numa imagem de terceiros, vira aviso para trocar o digest quando o upstream reconstruir. É o caso do `python:3.13-slim` do alert sink, com 5 HIGH em pacotes Python em 22/12/2026, e do blackbox exporter 0.30.0, com 5 HIGH no Go 1.27.4 em 26/12/2026 (Trivy 0.77.0), a versão mais nova publicada.

O `scripts/k3s-patch.sh` compara a versão do `cluster/k3d.yaml` com o canal do mesmo minor que o K3s publica. Avisa quando há patch novo e quando o minor está três ou mais atrás do `latest`, porque o canal de um minor sem suporte continua respondendo e pareceria em dia. Os avisos não reprovam. Sem resposta que dê para ler, reprova. Ele olha o arquivo, não o cluster no ar ([Versão do K3s](bootstrap.md#versão-do-k3s)).
