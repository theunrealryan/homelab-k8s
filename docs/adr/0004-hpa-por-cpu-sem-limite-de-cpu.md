# 0004. HPA por CPU, sem limite de CPU

Status: Aceita

Data: 2026-12-07

## Contexto

O prod tem HPA de 2 a 4 réplicas com alvo de 70% de CPU sobre um request de 100m. A API não tem limite de CPU, só de memória. Limite de CPU causa throttling por cota do CFS mesmo com CPU sobrando no nó.

## Decisão

Manter o HPA por CPU e não definir limite de CPU. O request de 100m funciona como sinal de escala, não como reserva de capacidade.

## Alternativas

- Limite de CPU na API: não adotado porque causa throttling por cota do CFS mesmo com CPU sobrando no nó.
- HPA por requisições por segundo, via prometheus-adapter ou KEDA: fica como alternativa para quando o objetivo for medir capacidade de escala.

## Consequências

- O alvo de 70% equivale a 70m de CPU por pod. Sem limite, pouca carga já passa disso, e o HPA chega ao máximo rápido.
- Todos os nós são containers na mesma máquina. Mais réplicas dão mais processos gunicorn para a mesma CPU física; a capacidade real não cresce na mesma proporção.
- No degrau de 10 para 300 req/s, em 14/12, as réplicas 3 e 4 ficaram prontas de 36 a 91 s depois do degrau (que começa 30 s depois do início do k6), e o p99 do k6 passou de 300 ms em 3 de 5 rodadas. Com as 4 réplicas prontas desde o início, na série seguinte, passou em 1 de 5. Esse é o par que se compara. Em 20/12, com o HPA começando em 2, passou em 1 de 5, mas é outro dia, com outra imagem da API e outro estado do host, e não entra na comparação ([HPA sob carga](../medicoes.md#hpa-sob-carga)).
- O atraso foi dividido em fases em 20/12/2026, com o mesmo `loadtest/hpa.js` no prod, cada rodada com o HPA começando em 2 réplicas, em k3d no notebook, sem VM do VirtualBox rodando e com a verificação de imagem na admissão. Foram dois conjuntos: três rodadas (seis réplicas novas) e cinco rodadas (dez), estas das 12:56 às 13:39 UTC. Os horários do Kubernetes têm resolução de 1 s, e o degrau começa 30 s depois do início do k6, pelo aquecimento a 10 req/s. Contado do início do k6, as três rodadas tiveram detecção de 41 a 56 s e total de 59 a 77 s.

  | Fase | 3 rodadas, mín a máx (s) | 5 rodadas, mín a máx (s) |
  |---|---|---|
  | Degrau de 300 req/s até o `SuccessfulRescale` do HPA | 11 a 26 | 15 a 39 |
  | `SuccessfulRescale` até `ScalingReplicaSet` | | 5 a 6 |
  | `ScalingReplicaSet` até `SuccessfulCreate` | | 5 a 12 |
  | `creationTimestamp` até `PodScheduled` | | 5 a 6 |
  | `SuccessfulRescale` até `PodScheduled` | 9 a 18 | 10 a 18 |
  | `PodScheduled` até `Initialized` (imagem e `initContainer` `migrate`) | 3 a 10 | 2 a 13 |
  | `Initialized` até `Ready` | 2 a 6 | 2 a 8 |
  | Degrau até `Ready` | 29 a 47 | 31 a 60 |

  Nas cinco rodadas, o `SuccessfulCreate` e o `PodScheduled` caem no mesmo segundo nas dez réplicas, e o `creationTimestamp` vem de 5 a 6 s antes deles. A réplica 4 é criada de 5 a 6 s depois da 3.

  O `policy.sigstore.dev`, o webhook da verificação de imagem ([ADR 0010](0010-verificacao-de-imagem-no-prod.md)), está nesse caminho. Pela métrica do apiserver, a validação levou em média de 5,1 a 5,7 s por rodada, nas 2 criações de pod (CREATE) e nas 3 a 4 atualizações do Deployment e do ReplicaSet (UPDATE), com o p99 no bucket de 2,5 a 10 s e nenhuma rejeição nova durante as rodadas; a mutação levou em média de 8 a 47 ms. No log do webhook, cada pod tem duas validações da mesma imagem, a do container `api` e a do `initContainer` `migrate`, de 2,5 a 3,1 s uma depois da outra.

  Pelos horários, cada rodada passa por uma validação do ReplicaSet (os 5 a 6 s entre o `SuccessfulRescale` e o `ScalingReplicaSet`) e por uma validação de CREATE por pod, em série: o CREATE da réplica 4 começou depois do retorno do CREATE da réplica 3. Do `SuccessfulRescale` ao `PodScheduled` passaram 10 a 12 s na réplica 3 e 16 a 18 s na réplica 4, de 20% a 32% e de 27% a 44% do degrau até `Ready`. A leitura vem dos horários do log do webhook e dos eventos.

  A partida do pod, do `PodScheduled` até `Ready`, levou 4 a 6 s nas rodadas 2 a 5. Na rodada 1 levou 13 e 21 s: a réplica de 21 s foi para o `k3d-homelab-agent-1` e baixou a imagem (10 s entre `Pulling` e `Pulled`), e a de 13 s já tinha a imagem no nó.
- O p99 do k6 ficou entre 59 e 94 ms nas três rodadas do primeiro conjunto, sem falha (0 de 54.000 requisições em cada), e uma descartou 2 iterações. Nas cinco rodadas do segundo, a mediana foi 49,1 ms (43,2 ms a 2,17 s), sem falha em nenhuma, e só a rodada 1 passou de 300 ms (2,17 s, com 779 iterações descartadas). Com o mesmo script, a mediana das cinco rodadas de 14/12 foi 351 ms; a diferença entre os dois dias não foi isolada, e a imagem da API e o host mudaram entre eles. A tabela por rodada está em [HPA sob carga](../medicoes.md#cinco-rodadas-em-2012-com-a-verificação-de-imagem).
- A detecção do HPA (15 a 39 s) foi a maior fase em 9 das 10 réplicas. A admissão (10 a 18 s do `SuccessfulRescale` ao `PodScheduled`) foi a segunda em 8 delas, a maior na réplica 4 da rodada 4 e, na réplica da rodada 1 que baixou a imagem, ficou atrás da partida do pod (12 contra 21 s). Uma métrica mais próxima da carga, como requisições por segundo por pod via prometheus-adapter ou KEDA, continua registrada como alternativa quando o objetivo for medir capacidade de escala.
- A leitura do código da v0.15.1 do policy-controller (com o cosign v3.0.5 que ele usa), em 20/12/2026, explicou a repetição. O cache por imagem, UID e `ResourceVersion` da política é consultado em `ValidatePolicy`, em `pkg/webhook/validator.go`, mas `FromContext`, em `pkg/webhook/cache.go`, devolve o `NoCache` (`pkg/webhook/nocache.go`, cujo `Get` retorna sempre `nil`) quando o contexto não traz um cache, e nenhum código do repositório chama `webhook.ToContext`; a única implementação de `ResultCache` é o `NoCache`. Cada validação refaz o caminho do atestado: com `enable-oci11`, `validAttestations` (`pkg/webhook/validation.go`) tenta `discoverAttestationsOCI11` e, se falhar ou não achar, cai em `VerifyImageAttestations` do cosign. Com `signatureFormat: bundle` na política, os dois listam os referrers do digest. A raiz do TUF não se repete a cada validação, porque `GetTrustedRoot` (`pkg/tuf/repo.go`) a guarda em memória até o período de resync. `validatePodSpec` verifica `initContainers` e depois `containers`, uma lista de cada vez, e só dentro de cada lista os containers vão em paralelo. Por isso o `migrate` e o `api`, com a mesma imagem, pagam a validação inteira duas vezes em série. No log do webhook, as duas validações do mesmo pod ficaram de 2,5 a 3,1 s uma da outra, e a política `static` do Postgres levou 4 ms. A leitura não separou quanto dos 2,5 s vai para a rede até o `ghcr.io` e quanto para a verificação do bundle, porque o log em nível `info` não marca o tempo por etapa.
- Duas saídas ficaram de fora nesta fase. Encurtar a detecção do HPA exigiria recriar o cluster local com `--kube-controller-manager-arg` e trocar o metrics-server empacotado do K3s, que tem resolução de 15 s. Tirar a migração do initContainer desfaria o motivo da [ADR 0005](0005-migrations-em-initcontainer.md), e a meta de p99 abaixo de 300 ms foi atendida pela mediana das cinco rodadas (49,1 ms). A decisão volta a ser revista se a mediana de cinco rodadas ficar acima de 300 ms, ou se uma versão do policy-controller trouxer cache de resultados configurável.

## Atualização de 2026-12-21: liveness na porta de métricas

O `GET /health` da liveness divide as 4 threads do gunicorn com o tráfego. Na rodada de 300 s do prod em 20/12, seis leituras seguidas passaram do timeout de 5 s e o kubelet reiniciou o container de uma réplica saturada. No dev, com 1 réplica e 1 CPU, a mesma saturação reiniciou o pod em 3 de 3 rodadas (6 falhas de Liveness cada, p99 de 10 s no k6). A liveness passou para `GET /metrics` na porta `metrics`, servida por uma thread própria (`app/wsgi.py`), com os mesmos tempos (período 10 s, timeout 5 s, 6 falhas): 0 restarts em 3 de 3 rodadas, com o pod fora do Service pela readiness durante a rodada. A sonda nova ainda reiniciou o pod em 86 s com o worker do gunicorn congelado de novo a cada respawn, e um congelamento único foi resolvido em 31 s pelo `timeout` do gunicorn, sem restart. Ela não percebe as quatro threads de requisição presas com o processo vivo; nesse caso, só a readiness e os alertas agem, e o pod não é reiniciado. As tabelas e os limites da medição estão em [Liveness na porta de métricas](../medicoes.md#liveness-na-porta-de-métricas-em-2112). Reversão da atualização: voltar `httpGet` para `/health` na porta `http` em `k8s/base/api-deployment.yaml`.

Reversão: trocar a métrica do HPA em `k8s/overlays/prod/hpa.yaml` ou acrescentar `limits.cpu` ao Deployment em `k8s/base/api-deployment.yaml`.
