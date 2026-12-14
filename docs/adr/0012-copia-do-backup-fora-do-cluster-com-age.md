# 0012. Cópia do backup fora do cluster, cifrada com age, por tarefa do Windows

## Contexto

O CronJob da [ADR 0011](0011-backup-agendado-com-restore-verificado.md) grava os dumps num PVC do local-path, no mesmo disco do banco. O `terraform.tfstate` existe só no notebook. Perder o notebook leva tudo junto. Não há conta de nuvem configurada para o cluster, e o notebook já sincroniza uma pasta do OneDrive.

## Decisão

- A cópia sai do host, não do cluster. `scripts/offsite-backup.sh` lê o caminho do volume no PV, copia os dumps prontos por `docker cp` e não precisa de nenhum Secret, papel ou saída de rede nova dentro do cluster.
- Cada arquivo é cifrado com age para uma chave pública antes de ir para a pasta sincronizada. A chave privada fica fora do repositório e da pasta, com ACL só para o usuário (`icacls`), e é usada apenas no restore.
- O `terraform.tfstate` vai junto, cifrado, quando o sha256 muda.
- Uma tarefa agendada do Windows roda o script todo dia às 21h30, meia hora depois do CronJob. Ficam 14 arquivos de cada tipo no destino.

## Consequências

- A cópia depende do notebook ligado, com o usuário logado e o Docker de pé no horário. Sem isso, a rodada do dia não acontece; a seguinte copia o que faltou, porque o script compara pelo nome, desde que o dump ainda esteja entre os 7 que o PVC guarda.
- O provedor da pasta vê os backups só cifrados; em texto claro ficam o log, a data do último sucesso e o sha256 do state. Quem tiver a chave privada lê todos os backups, e quem perder a chave perde os backups. Por isso ela precisa de uma cópia fora do notebook.
- Trocar o destino (S3, outro disco) muda só o `OFFSITE_DIR` ou o passo de cópia; a cifragem e a seleção dos arquivos continuam iguais.
- O restore não precisa do cluster: medido num Postgres avulso no Docker, 6 s do container parado até a contagem das linhas.
