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
- No degrau de 10 para 300 req/s, em 14/12, as réplicas 3 e 4 ficaram prontas de 36 a 91 s depois do início da carga, e o p99 do k6 passou de 300 ms em 3 de 5 rodadas. Com as 4 réplicas prontas desde o início, passou em 1 de 5; com o HPA começando em 2, em 20/12, também em 1 de 5. A capacidade para 300 req/s existe ([HPA sob carga](../../README.md#hpa-sob-carga)).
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

  Pelos horários, cada rodada passa por uma validação do ReplicaSet (os 5 a 6 s entre o `SuccessfulRescale` e o `ScalingReplicaSet`) e por uma validação de CREATE por pod, em série: o CREATE da réplica 4 começou depois do retorno do CREATE da réplica 3. Do `SuccessfulRescale` ao `PodScheduled` passaram 10 a 12 s na réplica 3 e 16 a 18 s na réplica 4, de 20% a 32% e de 27% a 44% do degrau até `Ready`. A leitura vem dos horários do log do webhook e dos eventos; a validação não foi desligada para comparar.

  A detecção, do degrau até o `SuccessfulRescale`, foi a maior fase em 9 das 10 réplicas; na outra, a admissão (16 s) passou a detecção (15 s). A partida do pod, do `PodScheduled` até `Ready`, levou 4 a 6 s nas rodadas 2 a 5. Na rodada 1 levou 13 e 21 s: a réplica de 21 s foi para o `k3d-homelab-agent-1` e baixou a imagem (10 s entre `Pulling` e `Pulled`), e a de 13 s já tinha a imagem no nó.
- O p99 do k6 ficou entre 59 e 94 ms nas três rodadas do primeiro conjunto, sem falha (0 de 54.000 requisições em cada), e uma descartou 2 iterações. Nas cinco rodadas do segundo, a mediana foi 49,1 ms (43,2 ms a 2,17 s), sem falha em nenhuma, e só a rodada 1 passou de 300 ms (2,17 s, com 779 iterações descartadas). Com o mesmo script, a mediana das cinco rodadas de 14/12 foi 351 ms. A tabela por rodada está em [HPA sob carga](../../README.md#cinco-rodadas-em-2012-com-a-verificação-de-imagem).
- A detecção do HPA (15 a 39 s) foi a maior fase em 9 das 10 réplicas. A admissão (10 a 18 s do `SuccessfulRescale` ao `PodScheduled`) foi a segunda em 8 delas, a maior na réplica 4 da rodada 4 e, na réplica da rodada 1 que baixou a imagem, ficou atrás da partida do pod (12 contra 21 s). Uma métrica mais próxima da carga, como requisições por segundo por pod via prometheus-adapter ou KEDA, continua registrada como alternativa quando o objetivo for medir capacidade de escala.

Reversão: trocar a métrica do HPA em `k8s/overlays/prod/hpa.yaml` ou acrescentar `limits.cpu` ao Deployment em `k8s/base/api-deployment.yaml`.
