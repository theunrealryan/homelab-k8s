# Decisões de arquitetura

[Voltar ao README](../../README.md)

Cada decisão tem contexto, decisão, alternativas e consequências.

| ADR | Decisão |
| --- | --- |
| [0001](0001-terraform-para-add-ons-kustomize-para-a-app.md) | Terraform para os add-ons, Kustomize para a aplicação |
| [0002](0002-postgres-em-statefulset-sem-operador.md) | Postgres em StatefulSet, sem operador |
| [0003](0003-dev-e-prod-no-mesmo-cluster.md) | Dev e prod no mesmo cluster |
| [0004](0004-hpa-por-cpu-sem-limite-de-cpu.md) | HPA por CPU, sem limite de CPU |
| [0005](0005-migrations-em-initcontainer.md) | Migrations em initContainer |
| [0006](0006-rate-limit-global-por-host.md) | Rate limit global por host no Traefik |
| [0007](0007-senhas-do-postgres-pelo-terraform-write-only.md) | Senhas do Postgres geradas pelo Terraform em campo write-only |
| [0008](0008-argo-cd-so-no-prod-com-sync-manual.md) | Argo CD só no prod, com sync manual da `main` |
| [0009](0009-tls-com-ca-local-na-porta-8443.md) | TLS com CA local do cert-manager na porta 8443 |
| [0010](0010-verificacao-de-imagem-no-prod.md) | Verificação de proveniência da imagem no prod com o policy-controller (Postgres na 0016) |
| [0011](0011-backup-agendado-com-restore-verificado.md) | Backup agendado com restore verificado no próprio job |
| [0012](0012-copia-do-backup-fora-do-cluster-com-age.md) | Cópia do backup fora do cluster, cifrada com age, por tarefa do Windows |
| [0013](0013-politica-de-orcamento-de-erro.md) | Política de orçamento de erro do prod |
| [0014](0014-digest-do-postgres-fixado-na-politica-de-admissao.md) | Digest do Postgres fixado na política de admissão do prod (substituída pela 0016) |
| [0015](0015-cluster-kubeadm-em-vms.md) | Cluster kubeadm em VMs do VirtualBox |
| [0016](0016-imagem-do-postgres-construida-e-atestada-no-repositorio.md) | Imagem do Postgres construída e atestada neste repositório |
| [0017](0017-repositorio-unico-para-app-e-gitops.md) | Repositório único para a aplicação e o GitOps |
| [0018](0018-api-com-papel-so-dml.md) | API com um papel do Postgres só com DML |
| [0019](0019-versao-da-tarefa-e-etag-forte.md) | Versão da tarefa como ETag forte, com `If-Match` opcional |
| [0020](0020-arquivamento-de-wal-e-pitr-no-dev.md) | Arquivamento de WAL e recuperação para um instante no dev |
