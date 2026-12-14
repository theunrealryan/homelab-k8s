# 0011. Backup agendado com restore verificado no próprio job

## Contexto

O backup era manual (`scripts/backup.sh`), e o restore só tinha sido testado uma vez. Um dump que nunca foi restaurado não prova nada. O cluster roda num notebook que nem sempre está ligado, e não há armazenamento fora do cluster por enquanto.

## Decisão

- CronJob por ambiente, às 21h de `America/Belem`, com `concurrencyPolicy: Forbid`, `startingDeadlineSeconds: 3600`, `activeDeadlineSeconds: 900`, `backoffLimit: 1` e `ttlSecondsAfterFinished` de 7 dias.
- Mesma imagem do Postgres, fixada pelo mesmo digest, porque ela já tem `pg_dump`, `pg_restore` e `initdb`, e no prod já é admitida pela política de imagem. Não há imagem própria para o job.
- O job grava o dump como `.partial` no PVC `postgres-backups`, sobe um Postgres efêmero no `/tmp` do pod, restaura o `.partial` e conta as linhas. Só um dump restaurado recebe o nome final, e restore com erro faz o job falhar. Ficam os 7 dumps mais recentes.
- Papel `backup` com `pg_read_all_data`, criado por `scripts/backup-role.sh` (idempotente, como superuser, com a senha lida por stdin). A senha fica num Secret próprio do Terraform, porque mudar o `data_wo` do Secret `postgres` gera senhas novas para todas as chaves.
- NetworkPolicy própria para o pod do backup, só com saída para o Postgres e o DNS, e entrada no Postgres liberada para ele.
- Alertas de último sucesso há mais de 26 h, de CronJob criado há mais de 26 h sem nenhum sucesso e de job falhado nas últimas 26 h.

## Consequências

- O kube-router demora para incluir o IP de um pod novo nas regras da NetworkPolicy. As duas primeiras execuções falharam com `Connection refused`, e o script passou a esperar o `pg_isready`.
- O papel `backup` não escreve nem cria objetos (testado com `INSERT` e `CREATE TABLE`).
- 500 mil linhas: dump de 14,6 MB e restore verificado em 4 s.
- O dump fica no mesmo cluster e no mesmo disco do banco. O backup protege contra erro lógico e contra perder o volume do Postgres, mas não contra perder o notebook. A cópia externa fica para quando houver destino fora dele.
- Com o notebook desligado às 21h, a rodada do dia se perde, e o alerta de 26 h avisa.
