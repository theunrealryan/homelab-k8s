# 0012. Cópia do backup fora do cluster, cifrada com age, por tarefa do Windows

Status: Aceita

Data: 2026-12-14

> Atualizada depois: o script passou a gravar o horário do último sucesso numa métrica lida pelo coletor textfile do node-exporter, e o Prometheus alerta quando ela passa de 26 h ou some por 1 h ([runbook](../runbooks/backup.md#offsitebackuptooold)). Uma rodada perdida continua possível, como diz a primeira consequência abaixo, mas passa a gerar alerta. Depois, o alerta passou a olhar a idade do dump mais novo de cada namespace no destino, lida do nome do arquivo, porque o horário da rodada ficava em dia mesmo quando a tarefa rodava sem dump novo para copiar.

> Atualizada depois (24/12/2026): o script copia o que já existe e depois espera até 60 min (`WAIT_MINUTES`) pelo cluster e pelo dump do dia de cada namespace, sem que um segure o outro. O dump do dia é o que veio depois das 21h de Belém mais recentes, que são 0h em UTC. Antes, a tarefa que começasse junto com o Docker falhava na hora. Isso acontece quando ela é iniciada à mão logo depois do boot, ou pelo próprio Windows se `StartWhenAvailable` estiver ligado. Cada chamada ao `kubectl` e ao `docker` tem limite de tempo, para uma trava não prender a tarefa. A retenção passou de 14 para 90 arquivos de cada tipo. Ela não pode ser menor que a do cluster, hoje 30: o script copiaria de novo e apagaria os mesmos dumps toda noite, e o `tests/backup/run.sh` falha se isso acontecer. Um dump que não copia passou a ser registrado e pulado; antes, ele impedia a cópia de todos os mais novos. O PVC guardava 7 dumps, o número que aparece nas Consequências, e passou a guardar 30.

## Contexto

O CronJob da [ADR 0011](0011-backup-agendado-com-restore-verificado.md) grava os dumps num PVC do local-path, no mesmo disco do banco. O `terraform.tfstate` existe só no notebook. Perder o notebook leva tudo junto. Não há conta de nuvem configurada para o cluster, e o notebook já sincroniza uma pasta do OneDrive.

## Decisão

- A cópia sai do host, não do cluster. `scripts/offsite-backup.sh` lê o caminho do volume no PV, copia os dumps prontos por `docker cp` e não precisa de nenhum Secret, papel ou saída de rede nova dentro do cluster.
- Cada arquivo é cifrado com age para uma chave pública antes de ir para a pasta sincronizada. A chave privada fica fora do repositório e da pasta, com ACL só para o usuário (`icacls`), e é usada apenas no restore.
- O `terraform.tfstate` vai junto, cifrado, quando o sha256 muda.
- Uma tarefa agendada do Windows roda o script todo dia às 21h30, meia hora depois do CronJob. Ficam 14 arquivos de cada tipo no destino.

## Alternativas

- Cópia feita por um job dentro do cluster: não adotada em favor da cópia pelo host, que não precisa de Secret, papel ou saída de rede nova no cluster.
- Destino em nuvem (S3, por exemplo): não há conta de nuvem configurada para o cluster. Trocar o destino muda só o `OFFSITE_DIR` ou o passo de cópia.

## Consequências

- A cópia depende do notebook ligado, com o usuário logado e o Docker de pé no horário. Sem isso, a rodada do dia não acontece; a seguinte copia o que faltou, porque o script compara pelo nome, desde que o dump ainda esteja entre os 7 que o PVC guarda.
- O provedor da pasta vê os backups só cifrados; em texto claro ficam o log, a data do último sucesso e o sha256 do state. Quem tiver a chave privada lê todos os backups, e quem perder a chave perde os backups. Por isso ela precisa de uma cópia fora do notebook.
- Trocar o destino (S3, outro disco) muda só o `OFFSITE_DIR` ou o passo de cópia; a cifragem e a seleção dos arquivos continuam iguais.
- O restore não precisa do cluster: medido num Postgres avulso no Docker, 6 s do container parado até a contagem das linhas.

Reversão: desativar a tarefa agendada do Windows; o CronJob da [ADR 0011](0011-backup-agendado-com-restore-verificado.md) continua gerando os dumps no PVC.
