# Runbook: recriar o cluster com os dados

Serve para trocar o que só vale na criação do cluster, como a versão do K3s em `cluster/k3d.yaml` ([Versão do K3s](../bootstrap.md#versão-do-k3s)). O `k3d cluster delete` apaga os volumes junto, então os dados do `tasks-dev` e do `tasks-prod` saem pela cópia cifrada e voltam com o `restore.sh`.

O workflow `recreate` ensaia estes passos num runner descartável com o `tests/recreate/run.sh`: sobe o K3s antigo, grava dados pela API, copia, apaga, sobe o K3s novo, restaura e compara linha a linha ([Ensaio](#ensaio)).

As duas APIs ficam fora do ar do passo 2 ao 7. Rode tudo na mesma janela do Git Bash, na raiz do clone:

```bash
cd <CLONE>
export OFFSITE_DIR=<PASTA_SINCRONIZADA>
ctx=k3d-homelab
work=<PASTA_TEMPORARIA>
chave=<CHAVE_AGE_VINDA_DE_FORA>
state_antigo="$work/state-antes-de-recriar-$(date +%Y%m%d)"
mkdir -p "$state_antigo"
```

`<PASTA_TEMPORARIA>` fica fora do clone e da pasta sincronizada, porque vai guardar dumps em texto claro. `<CHAVE_AGE_VINDA_DE_FORA>` é o caminho da chave privada lida de outro lugar que não este notebook: um pendrive ou o gerenciador de senhas. A chave de `~/.config/homelab-k8s` não serve aqui, porque o que se quer provar é que a cópia de fora abre os backups.

## O que se perde

| Item | Depois de recriar | O que fazer |
| --- | --- | --- |
| Tarefas do prod e do dev | Voltam pelo restore, com ids, versões e sequência | Passos 3, 4 e 7 |
| PVs do prod com `Retain` | Somem. O `Retain` protege contra apagar o PVC; o volume mora no container do nó, e o `k3d cluster delete` remove os dois | Nada: contam só os dumps |
| Dumps no PVC `postgres-backups` | Somem. O histórico fica na pasta sincronizada | Nada |
| Arquivo de WAL do dev | Some, e com ele a volta a um instante anterior à recriação ([PITR](backup.md#recuperar-o-dev-para-um-instante-pitr)). O arquivo novo começa com o banco novo | Fazer antes qualquer recuperação a um instante que ainda interesse |
| State do Terraform | Descreve recursos que não existem mais. Não guarda senha: os Secrets usam `data_wo` | Passo 5: mover para uma pasta com data |
| Senhas do Postgres, do Grafana e do Argo CD | O Terraform gera outras. O dump não leva senha de papel, e o `restore.sh` usa a do Secret novo | Ler as novas com os comandos do passo 8 |
| CA local | Outra chave, mesmo nome. Um navegador com a CA antiga recusa o site | Passo 8, só se ela estava instalada |
| Histórico do Prometheus (3 dias) e do Loki (72 h) | Some, com os silences do Alertmanager | Exportar antes o que ainda interessar |
| Métrica da cópia externa | O arquivo mora no container do nó | A cópia do passo 8 grava de novo |
| Tarefa agendada `homelab-offsite-backup` | Continua no Windows e serve ao cluster novo, que tem os mesmos nomes de contexto e de nó | Desligar no passo 1 e religar no passo 8 |
| Mudança feita à mão no cluster | Some | Conferir na pré-condição do Argo CD e do Terraform |

## Pré-condições

Não comece se alguma falhar.

| Condição | Conferência |
| --- | --- |
| Clone na `main`, sem mudança local | `git fetch origin && git status -sb` mostra só `## main...origin/main` |
| O prod roda a `main`. O `bootstrap.sh` sincroniza o prod em `origin/main`; se ela estiver à frente, recriar também promove | `kubectl get application tasks-prod -n argocd --context k3d-homelab -o jsonpath='{.status.sync.status}'` responde `Synced` |
| Nenhuma mudança à mão nos add-ons | `terraform -chdir=infra/terraform plan` responde `No changes`, e a comparação dos charts, abaixo, só lista as três diferenças esperadas |
| Nenhum namespace fora do repositório | `kubectl get ns --context k3d-homelab` lista só os do Kubernetes, `tasks-dev`, `tasks-prod`, `monitoring`, `node-exporter`, `argocd`, `cert-manager` e `cosign-system` |
| Backup do dia nos dois namespaces | `kubectl get cronjob -A --context k3d-homelab -o custom-columns=NS:.metadata.namespace,SUCESSO:.status.lastSuccessfulTime` |
| Cópia externa do dia | `cat "$OFFSITE_DIR/last-success"`, e o cliente da nuvem sem envio pendente |
| Chave age fora do notebook | `diff <(age-keygen -y "$chave") ~/.config/homelab-k8s/age-recipient.txt` não mostra diferença |
| State copiado | `sha256sum < infra/terraform/terraform.tfstate` igual a `cut -d' ' -f1 "$OFFSITE_DIR/terraform/last.sha256"`. Diferente quer dizer que houve um `apply` depois da última cópia: rode `bash scripts/offsite-backup.sh` antes de começar |
| GitHub acessível e imagem nova do K3s no disco | `gh auth status` e `docker pull "$(sed -n 's/^image: //p' cluster/k3d.yaml)"` |
| `kubectl` a no máximo uma minor do K3s novo ([regra do Kubernetes](https://kubernetes.io/releases/version-skew-policy/#kubectl)) | `kubectl version --client` comparado com a imagem do `cluster/k3d.yaml` |
| Cota de download do Docker Hub com folga | O comando abaixo mostra 50 ou mais em `ratelimit-remaining` |
| Notebook na tomada, sem suspensão automática, longe das 21h e das 21h30 | O CronJob e a tarefa agendada rodam nesses horários |

O `plan` compara versão e values dos charts e não vê um objeto deles alterado no cluster. Esta comparação vê, e só lê:

```bash
helm list -A --kube-context k3d-homelab -o json |
  jq -r '.[] | select(.name | startswith("traefik") | not) | "\(.name) \(.namespace)"' | tr -d '\r' |
  while read -r release ns; do
    helm get manifest "$release" -n "$ns" --kube-context k3d-homelab |
      KUBECTL_EXTERNAL_DIFF='diff -q' kubectl diff --context k3d-homelab -f - 2>&1 | grep -oE '(LIVE|error)[^ ]*'
  done
```

Três linhas são esperadas, todas do policy-controller: os dois webhooks `policy.sigstore.dev`, em que o próprio controlador grava a CA, e o `PodDisruptionBudget`, que o chart escreve sem namespace. Os releases `traefik` e `traefik-crd` são do K3s.

O cluster novo nasce sem nenhuma imagem e baixa todas de novo, sem login. O Docker Hub limita os downloads anônimos por endereço de internet, e com a cota esgotada o passo 6 falha com o cluster antigo já apagado. A consulta abaixo, da [documentação do Docker](https://docs.docker.com/docker-hub/usage/pulls/), usa `HEAD` e não gasta cota; `w=3600` é a janela em segundos:

```bash
token=$(curl -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull" | jq -r .token)
curl -sI -H "Authorization: Bearer $token" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest | grep -i '^ratelimit'
```

## Passos

### 1. Desligar a tarefa agendada

Se ela rodar entre os passos 6 e 7, copia para a pasta os dumps de um banco ainda sem os dados.

```bash
MSYS_NO_PATHCONV=1 schtasks /Change /TN homelab-offsite-backup /DISABLE
```

### 2. Parar as APIs

A indisponibilidade começa aqui. Com as APIs paradas, o que for copiado é tudo o que existe.

```bash
for ns in tasks-dev tasks-prod; do
  kubectl scale deploy/tasks-api --replicas=0 -n $ns --context "$ctx" &&
    kubectl wait --for=delete pod -l app.kubernetes.io/name=tasks-api -n $ns --context "$ctx" --timeout=90s &&
    echo "$ns parado"
done
```

Siga só com os dois `parado`.

### 3. Último backup e cópia externa

```bash
job=antes-de-recriar-$(date +%Y%m%d-%H%M%S)
for ns in tasks-dev tasks-prod; do
  kubectl create job "$job" --from=cronjob/postgres-backup -n $ns --context "$ctx" &&
    kubectl wait --for=condition=complete "job/$job" -n $ns --context "$ctx" --timeout=300s
done
WAIT_MINUTES=0 bash scripts/offsite-backup.sh
```

O script tem de terminar com `failed=0`. Espere o cliente da nuvem enviar os arquivos.

### 4. Provar que a cópia tem os dados

O `verify-backup.sh` pega a cópia mais recente de cada namespace, decifra com a chave de fora e compara com o banco, que ainda está de pé: todas as linhas de todas as tabelas, a posição da sequência e as migrations.

```bash
for ns in tasks-dev tasks-prod; do
  AGE_IDENTITY_FILE="$chave" bash scripts/verify-backup.sh $ns "$work/$ns.dump" "$ctx"
done
```

Cada namespace precisa de uma linha `ok <NS>: <N> tarefas`, com a contagem que você espera; 0 é válido num banco vazio. Com chave errada, cópia ausente ou corrompida, API do cluster fora ou qualquer diferença, o script sai com `FALHOU em <NS>` e apaga o `$work/<NS>.dump`. Um arquivo que ficou ali passou na prova. Não repita este passo depois do passo 5: a comparação seria com o banco novo, e o script apagaria o arquivo já provado.

São esses arquivos que o passo 7 restaura. Não escolha de novo "o mais recente" da pasta depois de recriar: o `bootstrap.sh` faz backups do banco novo, e o dump mais recente passa a ser o de um banco sem os seus dados.

### 5. Apagar o cluster

> **Ponto sem volta.** Até aqui nada se perdeu, e [voltar atrás](#voltar-atrás) leva segundos. Depois do `k3d cluster delete`, os dados só existem nos dumps. Siga apenas com os dois `ok` do passo 4 e com os dois arquivos já na nuvem.

```bash
k3d cluster delete homelab && mv infra/terraform/terraform.tfstate* "$state_antigo/"
```

O `mv` tira o state antigo do clone sem apagá-lo, para o Terraform começar vazio, como no primeiro `bootstrap.sh`. Ele só pode sair depois do `delete`: antes disso ainda descreve o cluster que está de pé. Se ficar no lugar por engano, o resultado é o mesmo. Num ensaio com o state antigo mantido, o `plan` marcou os recursos como apagados fora do Terraform e criou os 56 de novo, igual ao ensaio com ele movido ([run 51665675355](https://github.com/theunrealryan/homelab-k8s/actions/runs/51665675355)). Não traga o state antigo de volta depois do passo 6: ele não conhece o cluster novo.

### 6. Subir o cluster novo

```bash
BACKUP_DIR="$work" bash scripts/bootstrap.sh
kubectl get nodes --context "$ctx"
```

O script termina com `pronto`, o smoke do prod e os nós na versão do `cluster/k3d.yaml`. Ele não continua de onde parou: se falhar, corrija a causa, rode `k3d cluster delete homelab`, mova o state da tentativa para outra pasta, sem gravar por cima do que está em `$state_antigo`, e rode de novo. Um registry que recusa downloads aparece como `ImagePullBackOff` no `kubectl get pods -A` e, no Terraform, como `context deadline exceeded` depois de 10 min; espere a cota voltar antes de repetir. Aconteceu em dois ensaios, com o `429 Too Many Requests` do ECR público na imagem do Redis do Argo CD ([exemplo](https://github.com/theunrealryan/homelab-k8s/actions/runs/51662661427/job/159695449321)). Se a versão nova do K3s for a causa, ponha a imagem antiga no `cluster/k3d.yaml` só no clone e suba com ela; os dumps servem às duas.

### 7. Restaurar e comparar

```bash
for ns in tasks-dev tasks-prod; do
  CONFIRM=$ns BACKUP_DIR="$work" bash scripts/restore.sh $ns "$work/$ns.dump" "$ctx" &&
    bash scripts/verify-backup.sh $ns "$work/$ns.dump" "$ctx"
done
```

São de novo duas linhas `ok <NS>`, com as contagens do passo 4. Aqui o `AGE_IDENTITY_FILE` fica de fora: a comparação é com o dump já provado. As tarefas `bootstrap` que o script cria no dev somem no restore. A API volta a responder alguns segundos depois do fim do `restore.sh`, quando o Traefik refaz a rota; até lá a resposta é 503.

### 8. Conferir e religar

```bash
kubectl get secret homelab-ca -n cert-manager --context "$ctx" -o jsonpath='{.data.ca\.crt}' | base64 -d > homelab-ca.crt
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.dev.localhost homelab-ca.crt
bash scripts/smoke.sh https://127.0.0.1:8443 tasks.localhost homelab-ca.crt
job=depois-de-recriar-$(date +%Y%m%d-%H%M%S)
for ns in tasks-dev tasks-prod; do
  kubectl create job "$job" --from=cronjob/postgres-backup -n $ns --context "$ctx" &&
    kubectl wait --for=condition=complete "job/$job" -n $ns --context "$ctx" --timeout=300s
done
WAIT_MINUTES=0 bash scripts/offsite-backup.sh
MSYS_NO_PATHCONV=1 schtasks /Change /TN homelab-offsite-backup /ENABLE
bash scripts/prod-preflight.sh origin/main "$ctx" data-postgres-0,postgres-backups
bash scripts/post-reboot.sh
docker exec k3d-homelab-server-0 sh -c 'ls -l /var/lib/rancher/k3s/server/logs/audit.log'
```

O `post-reboot.sh` pode sair com 2 enquanto algo ainda sobe; espere e rode de novo até sair com 0. O último comando mostra só o tamanho e a hora do [audit log da API](../seguranca.md#audit-log-da-api): o tamanho tem que ser maior que zero e a hora, em UTC, dos últimos minutos.

As senhas novas do Grafana e do Argo CD saem com os comandos que o Terraform imprime:

```bash
terraform -chdir=infra/terraform output -raw grafana_admin_password_command
terraform -chdir=infra/terraform output -raw argocd_admin_password_command
```

O cluster novo tem a imagem do Traefik só no nó em que ele subiu. Baixe-a nos três: quando um nó morre, o Traefik muda para outro depois de 30 s ([Perda de um nó](../medicoes.md#perda-de-um-nó)), e sem a imagem lá a volta espera o download.

```bash
imagem="docker.io/$(kubectl get deployment traefik -n kube-system --context "$ctx" -o jsonpath='{.spec.template.spec.containers[0].image}')"
for no in k3d-homelab-server-0 k3d-homelab-agent-0 k3d-homelab-agent-1; do
  docker exec "$no" crictl pull "$imagem"
done
```

Se `certutil -user -store Root "homelab local CA"` acha um certificado, ele é da CA antiga: troque pelo novo ([TLS](../entrega.md#tls)).

```bash
certutil -user -delstore Root "homelab local CA"
certutil -user -addstore Root homelab-ca.crt
```

Com tudo conferido, apague os dumps em texto claro. O `BACKUP_DIR` dos passos 6 e 7 põe na mesma pasta os dumps que os scripts tiram do banco; sem ele, iriam para `backups/`, no clone. O state antigo tem cópia cifrada em `$OFFSITE_DIR/terraform`:

```bash
rm "$work"/tasks-*.dump
```

## Voltar atrás

Antes do passo 5, basta devolver as réplicas e religar a tarefa. O HPA do prod volta a ajustar o número sozinho:

```bash
kubectl scale deploy/tasks-api --replicas=1 -n tasks-dev --context "$ctx"
kubectl scale deploy/tasks-api --replicas=2 -n tasks-prod --context "$ctx"
MSYS_NO_PATHCONV=1 schtasks /Change /TN homelab-offsite-backup /ENABLE
```

Depois do passo 5 não há volta ao cluster antigo, só para a frente: subir um cluster, na versão nova ou na antiga, e restaurar os dumps do passo 4.

## Ensaio

O `tests/recreate/run.sh` parte da imagem do K3s em `OLD_K3S_IMAGE`, no `recreate.yml`, e tem como destino a do `cluster/k3d.yaml`. O workflow roda no dia 1 de cada mês às 09h37 UTC, sob demanda e em PR que muda a versão do K3s, o Postgres de `k8s/base` ou um dos scripts deste runbook. Ele leva uns 18 min, porque sobe dois clusters; nos outros PRs, o `from-scratch` do workflow `bootstrap` já cobre a subida do zero. Depois de recriar o cluster de verdade, atualize o `OLD_K3S_IMAGE` para a versão que ficou no ar.

O dev e o prod recebem 15 tarefas cada, com textos diferentes, acentos, aspas e barra invertida. As duas últimas criadas são apagadas, para a sequência ficar à frente do maior id. A mesma quantidade nos dois lados faz um dump trocado passar na contagem e falhar na comparação das linhas.

Tempos no [run 51696772263](https://github.com/theunrealryan/homelab-k8s/actions/runs/51696772263), num runner do GitHub:

| Etapa | Tempo |
| --- | --- |
| Parar as duas APIs | 28 s |
| Backup nos dois namespaces e cópia cifrada | 23 s |
| Conferir a cópia com a chave de fora | menos de 1 s |
| Apagar o cluster | 15 s |
| Subir o cluster novo com o `bootstrap.sh` | 494 s |
| Restaurar os dois namespaces | 38 s |
| **APIs fora do ar, do passo 2 ao 7** | 598 s |

Depois do restore, a primeira tarefa criada pela API recebeu o id seguinte ao da sequência antiga, a API estava conectada só como `tasks_app`, o CronJob disparou pelo agendador nos dois namespaces, a cópia externa gravou a métrica de novo, e o `prod-preflight.sh` e o `post-reboot.sh` saíram com 0.

O `tests/backup/verify.sh` roda em todo PR, no job `postgres-check`, e cobre o `verify-backup.sh` e o `backup.sh` contra um Postgres de verdade com 0 e com 3 tarefas: chave errada, cópia ausente, corrompida ou cortada, API fora e banco mudado depois da cópia têm de ser recusados.

Sem o restore e com os dumps trocados, o ensaio reprova na comparação ([run 51662661427](https://github.com/theunrealryan/homelab-k8s/actions/runs/51662661427)). O `workflow_dispatch` repete os dois casos com `fault` em `skip-restore` ou `swapped-dumps`.

No Windows, muda o seguinte em relação ao runner:

- O `bootstrap.sh` inteiro só foi medido no runner Linux. No Docker Desktop do Windows foi medido só o trecho que fixa o IP dos nós, num cluster de teste ([IP fixo dos nós](../bootstrap.md#ip-fixo-dos-nós)).
- O Terraform demora mais. No [ensaio manual](../backup-dr.md#ensaio-de-recuperação-do-zero) feito no notebook ele levou 347 s, contra 135 s no runner. Somada essa diferença, a estimativa de indisponibilidade é de 14 min, mais o tempo de conferir cada passo e de esperar a nuvem.
- A cota do Docker Hub é a da internet de casa, dividida com tudo o que baixa imagem nela.
- A chave age vem de outro lugar e o destino é a pasta do cliente da nuvem. No runner, os dois eram pastas temporárias.
- A tarefa agendada, a CA no navegador e a conferência do envio para a nuvem só existem no Windows.
