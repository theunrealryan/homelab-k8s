# Pré-requisitos e subida do zero

[Voltar ao README](../README.md)

## Pré-requisitos

| Ferramenta | Versão usada |
| --- | --- |
| Docker (Desktop ou Engine) | 29.1 |
| k3d | 5.9.0 |
| kubectl | 1.34.1 (com Kustomize 5.7.1 embutido); o K3s do `cluster/k3d.yaml` é o v1.35.12, uma minor acima, dentro da diferença que o kubectl aceita ([Versão do K3s](#versão-do-k3s)) |
| Terraform | 1.17 |
| curl e jq | para o `smoke.sh`; o `prod-sync.sh` também usa o jq |
| GitHub CLI (`gh`) | 2.105, autenticado, para o `gh attestation verify` do `prod-preflight.sh` |
| k6 | 2.4, só para os testes de carga |

O cluster usa as portas 8080, 8443 e 6550 do `127.0.0.1`, a rede `172.20.0.0/16` do Docker (`subnet` no `cluster/k3d.yaml`) e cerca de 5 GiB de memória (ver [Consumo medido](medicoes.md#consumo-medido)). O Terraform baixa os charts da internet. No Windows os comandos abaixo rodam no Git Bash. Ele troca um argumento que começa com `/` por um caminho do Windows, então os comandos que passam um caminho a um container usam `sh -c '...'`, que funciona igual no Linux e no macOS.

## Subir do zero

```bash
bash scripts/bootstrap.sh
```

O script faz, em ordem:

1. **Cluster.** Cria o cluster com `cluster/k3d.yaml`, fixa o IP de cada container ([IP fixo dos nós](#ip-fixo-dos-nós)) e aplica os namespaces `tasks-dev` e `tasks-prod`.
2. **Terraform.** Roda `init`, `plan` e `apply`, e depois o `plan` de novo com `-detailed-exitcode`, para provar que ele é idempotente.
3. **Dev.** Aplica o overlay dev, que puxa do GHCR a mesma imagem fixada no prod, espera o Postgres, cria o papel `tasks_app` da API com o `app-role.sh` (a senha vem do Secret `postgres-api`), espera a API, cria o papel de backup, roda o smoke em HTTPS e grava 3 tarefas.
4. **Backup e restore no dev.** Roda um job a partir do CronJob de backup, que restaura o próprio dump e confere a contagem, e tira um dump com o `backup.sh`. Apaga o PVC `data-postgres-0`, sobe o Postgres num volume vazio e confere que o papel `tasks_app` não existe. Restaura com o `restore.sh`, que repõe o papel, recria o papel de backup, roda um segundo job de backup, confere que a contagem voltou e que a API conectou como `tasks_app`, e repete o smoke.
5. **PITR no dev.** Roda o `tests/pitr/check.sh`, descrito abaixo.
6. **Prod.** O `prod-preflight.sh` confere que a política de admissão aceita o Postgres da revisão e que o atestado dele passa no `gh attestation verify`. O script sincroniza o prod pelo Argo CD no SHA de `origin/main` (ou `SYNC_REVISION`) e roda o `app-role.sh` do prod enquanto o Argo espera; se ele falhar, mostra a fase e a mensagem do `operationState` do Application. Com o sync terminado, cria o papel de backup.
7. **Backup e volumes do prod.** Roda um job de backup, muda os PVs do `data-postgres-0` e do `postgres-backups` para `reclaimPolicy: Retain` (a `local-path` os cria com `Delete`) e roda o `prod-preflight.sh` de novo, exigindo que esses dois sejam os únicos PVs do `tasks-prod` e que ambos estejam com `Retain`. Termina com o smoke do prod.

O certificado da CA usado pelo smoke fica num diretório temporário.

Depois do restore, o passo `pitr no dev` (`tests/pitr/check.sh`) cria 5 tarefas, registra o `now()` do banco, espera o arquivamento natural do segmento, apaga as 5, força a troca de WAL e roda o `pitr-restore.sh` para os dois instantes: a contagem tem de ser igual à de antes do `DELETE` no primeiro e à de depois no segundo ([Arquivamento de WAL](backup-dr.md#arquivamento-de-wal-e-recuperação-para-um-instante-dev)). O passo levou 100 s no run 50951000940, dos quais 55,2 s de espera pelo `archive_timeout`.

O passo que apaga o PVC do dev só roda num cluster que o próprio script acabou de criar. Duas guardas: o `k3d cluster create` recusa um cluster `homelab` que já existe e o `set -e` encerra o script antes de qualquer outro comando; e, imediatamente antes de apagar, o script exige que o PVC `data-postgres-0` tenha sido criado depois do início da execução (a conferência usa `date -d` do GNU, e falha sem apagar se o comando não existir ou não ler a data). A variável `fresh`, marcada depois do `k3d cluster create`, repete a primeira guarda dentro do próprio bloco. Para ensaiar o restore num cluster com dados, use o `restore.sh` direto ([Backup e restore](backup-dr.md#backup-e-restore)).

Depois do script e do teste de sinais, o workflow roda `tests/rotation/run.sh`, que troca a senha do `tasks_app` no `tasks-dev` pelo Terraform, aplica no banco, reinicia a API sob carga e confere que a senha nova conecta, a antiga é recusada e nenhuma gravação confirmada some ([rotação da senha](runbooks/tasks-api.md#rotação-da-senha-do-tasks_app)). Ele acrescenta cerca de 60 s ao job.

O último passo do job é o `tests/reboot/run.sh`, que para os 3 nós e o load balancer, sobe tudo na ordem inversa dos IPs e exige, em até 240 s: o mesmo IP em cada container, nenhum `failed to find interface` no log do k3s, os 3 nós Ready, `/ready` com 200 no prod e no dev pela 8443 e o `scripts/post-reboot.sh` saindo com 0. Sem o IP fixo, o mesmo teste falhou no [run 51654132516](https://github.com/theunrealryan/homelab-k8s/actions/runs/51654132516): os dois agents trocaram de IP e o server não subiu.

Depois ele repete a rodada com a saída da rede do k3d para a internet rejeitada na chain `DOCKER-USER`, como no `tests/controls/offline.sh`, e com `docker kill` no lugar do `docker stop`: um notebook que perde energia e liga sem rede. Com a parada ordenada, o prod não volta sem internet ([Reinício sem internet](runbooks/platform.md#reinício-sem-internet)). No [run 51660040210](https://github.com/theunrealryan/homelab-k8s/actions/runs/51660040210), tudo ficou pronto em 57 s com internet e em 62 s sem ela, e o passo inteiro levou 131 s. Sem internet, os nós e o `/ready` têm os mesmos 240 s, e o `post-reboot.sh` tem 480 s, porque o HPA pode pedir uma réplica que a admissão nega e só volta atrás uns 5 min depois ([Reinício sem internet](runbooks/platform.md#reinício-sem-internet)).

O workflow `bootstrap` roda esse script num runner vazio do GitHub em PR, em push na `main`, sob demanda e pelo cron `17 9 * * 1` (segunda-feira, 09h17 UTC). O cron existe desde 14/12/2026 e saiu do minuto 00 em 21/12, porque a [documentação do GitHub](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule) aponta esse minuto como horário de carga alta, em que execuções agendadas podem atrasar ou ser descartadas. Até 25/12/2026 nenhuma execução agendada tinha sido registrada, nem do `bootstrap` nem do `rescan`.

Em PR e em push, o job `changes` só libera o job pesado `from-scratch` quando a mudança toca um caminho do filtro, no passo `filter` de `.github/workflows/bootstrap.yml`; a execução agendada e a manual não passam pelo filtro. O `from-scratch` não bloqueia o merge: as regras da `main` exigem `app`, `manifests`, `terraform` e `e2e`.

Na primeira execução, o script terminou em 232 s: 31 s para o cluster, 123 s de Terraform (33 recursos), 37 s do dev e 41 s do sync e do smoke do prod.

Os namespaces da aplicação vêm antes do Terraform porque ele grava os Secrets `postgres`, `postgres-api` e `postgres-backup` dentro deles e cria as Roles do Argo CD no `tasks-prod`. O Terraform também instala o Argo CD com o Application `tasks-prod`, sem sync automático: o prod só sobe no primeiro sync (ver [Argo CD](entrega.md#argo-cd)). O Terraform vem antes do overlay porque o overlay inclui um `ServiceMonitor`, que depende das CRDs do Prometheus Operator.

Os hosts `*.localhost` resolvem para `127.0.0.1` em navegadores e no curl. O `smoke.sh` não depende disso: com o certificado da CA ele usa `--resolve`, e sem ele manda o host no cabeçalho `Host`.

### IP fixo dos nós

Sem IP fixo, o Docker dá a cada container o menor endereço livre na ordem em que eles sobem. Com o `subnet` do `cluster/k3d.yaml`, o k3d 5.9.0 fixa só o IP do server; os agents e o load balancer continuam variando. No [laboratório de 24/12/2026](https://github.com/theunrealryan/homelab-k8s/actions/runs/51652314665), num cluster recém-criado sem mais nada, subir os agents antes do server deu o IP dele a um agent: o `k3d-homelab-server-0` não subiu (`Address already in use`), nem depois de reiniciar o Docker.

Por isso o `bootstrap.sh`, logo depois do `k3d cluster create`, lê o IP que cada container recebeu, para o cluster, reconecta cada um à rede com `docker network connect --ip` no mesmo IP e sobe o cluster de novo, em 37 s no [run 51654887392](https://github.com/theunrealryan/homelab-k8s/actions/runs/51654887392). O load balancer entra na lista para não ocupar o IP de um nó. O IP não muda, então o `INTERNAL-IP`, o EndpointSlice da API e o `node_cidr` do Terraform continuam valendo.

O cluster para porque reconectar um nó em execução remove a interface `flannel.1`: no mesmo laboratório, os nós seguiram Ready, mas só 3 de 9 conexões entre pods passaram, as de dentro do mesmo nó. Trocar o IP em vez de manter o que o nó já tinha fez o k3s dos agents registrar 6 e 7 falhas de `failed to find interface` na subida seguinte.

Isso só vale para um cluster criado por essa versão do script. Um cluster mais antigo segue com IP dinâmico até ser recriado. Para ver o IP fixado de cada container (vazio quando é dinâmico):

```bash
docker ps -a --filter label=k3d.cluster=homelab --format '{{.Names}}' | xargs docker inspect \
  --format '{{.Name}} {{range .NetworkSettings.Networks}}{{with .IPAMConfig}}{{.IPv4Address}}{{end}}{{end}}'
```

Para destruir tudo:

```bash
k3d cluster delete homelab
rm -f infra/terraform/terraform.tfstate*
```

Se instalou a CA local no sistema (`homelab local CA`), remova-a:

- Windows: `certutil -user -delstore Root "homelab local CA"`
- Linux, Debian e Ubuntu: `sudo rm /usr/local/share/ca-certificates/homelab-ca.crt && sudo update-ca-certificates --fresh`
- macOS: `sudo security remove-trusted-cert -d homelab-ca.crt && sudo security delete-certificate -c "homelab local CA" -t /Library/Keychains/System.keychain`

A instalação e a remoção no Chrome do Linux estão em [TLS](entrega.md#tls).

Se o script parar entre o `k3d cluster stop` e o `k3d cluster start`, o cluster fica parado e um container pode ficar fora da rede. Nada se perde, porque o cluster acabou de ser criado: rode `k3d cluster delete homelab` e comece de novo. Num cluster já criado e com dados, não repita esses comandos à mão. No Docker Desktop, o `k3d cluster start` recria um container `tools`, que pega o menor IP livre e pode tomar o do load balancer.

No Docker Desktop 4.54.0 para Windows, os mesmos comandos num cluster de teste com um server e dois agents mantiveram o IP dos quatro containers depois de `docker kill` e da subida na ordem inversa.

## Versão do K3s

A imagem do `cluster/k3d.yaml` só vale na criação do cluster. Mudar a tag não atualiza um cluster que já existe: ele segue na versão em que nasceu até ser apagado e recriado com o `bootstrap.sh`, e `k3d cluster delete` apaga também os volumes. Os passos para recriar sem perder os dados do dev e do prod estão no [runbook](runbooks/recriar-cluster.md), que só começa com uma cópia da chave age guardada fora do notebook. Para ver a versão em uso:

```bash
kubectl get nodes --context k3d-homelab
```

Em 24/12/2026 o arquivo passou da v1.35.5 para a v1.35.12, e os três nós do cluster `homelab` do host continuavam na v1.35.5+k3s1. O motivo da troca são duas falhas do Kubernetes corrigidas na 1.35.12, que valem para esse cluster enquanto ele não for recriado:

| CVE | Componente | CVSS | O que o atacante precisa ter |
| --- | --- | --- | --- |
| [CVE-2026-126533](https://github.com/kubernetes/kubernetes/issues/144790) | `kube-controller-manager`: um `ownerReference` forjado pode entregar o token do garbage collector, que lê Secrets de todos os namespaces | 8.8 | Usuário autenticado que cria recursos e controla Services, Pods ou Nodes |
| [CVE-2026-124275](https://github.com/kubernetes/kubernetes/issues/144789) | `kube-apiserver`: condição de corrida que pode executar código no processo da API ou derrubá-lo | 8.0 | Usuário autenticado que cria ou altera CRDs e lê os recursos delas |

O K3s embute os dois componentes no próprio binário, então a correção vem com a imagem do nó. Os componentes empacotados mudam junto, segundo as notas da [v1.35.5](https://github.com/k3s-io/k3s/releases/tag/v1.35.5%2Bk3s1) e da [v1.35.12](https://github.com/k3s-io/k3s/releases/tag/v1.35.12%2Bk3s1) e o `go.mod` de cada uma (kube-router):

| Componente | v1.35.5+k3s1 | v1.35.12+k3s1 |
| --- | --- | --- |
| Traefik | 3.6.13 (chart 39.0.7) | 3.8.1 (chart 40.1.0) |
| CoreDNS | 1.14.3 | 1.15.0 |
| metrics-server | 0.8.1 | 0.9.1 |
| kube-router (NetworkPolicy) | 2.6.3 | 2.12.1 |
| local-path-provisioner | 0.0.36 | 0.0.38 |
| containerd | 2.2.3 | 2.2.10 |
| runc | 1.4.2 | 1.6.0 |

O workflow `rescan`, agendado para toda segunda-feira, avisa quando sai um patch novo do mesmo minor ou quando o minor chega ao fim do suporte ([Job rescan](seguranca.md#job-rescan)).
