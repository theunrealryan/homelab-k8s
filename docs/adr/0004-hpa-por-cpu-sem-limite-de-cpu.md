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
- No degrau de 10 para 300 req/s, as réplicas 3 e 4 ficaram prontas de 36 a 91 s depois do início da carga, e o p99 do k6 passou de 300 ms em 3 de 5 rodadas. Com as 4 réplicas prontas desde o início, passou em 1 de 5. A capacidade para 300 req/s existe ([HPA sob carga](../../README.md#hpa-sob-carga)).
- O atraso foi dividido em fases em 20/12/2026, com três rodadas do mesmo `loadtest/hpa.js` no prod, cada uma com o HPA começando em 2 réplicas, em k3d no notebook, sem VM do VirtualBox rodando e com a verificação de imagem na admissão. Foram seis réplicas novas (duas por rodada), e os horários do Kubernetes têm resolução de 1 s:

  | Fase | Mín a máx (s) |
  |---|---|
  | Degrau de 300 req/s até o `SuccessfulRescale` do HPA | 11 a 26 |
  | `SuccessfulRescale` até `PodScheduled` | 9 a 18 |
  | `PodScheduled` até `Initialized` (imagem e `initContainer` `migrate`) | 3 a 10 |
  | `Initialized` até `Ready` | 2 a 6 |
  | Degrau até `Ready` | 29 a 47 |

  O degrau começa 30 s depois do início do k6, pelo aquecimento a 10 req/s. Contado do início do k6, a detecção foi de 41 a 56 s e o total, de 59 a 77 s. Entre o `SuccessfulRescale` e `PodScheduled`, o pod apareceu de 6 a 13 s depois do evento e foi agendado de 3 a 6 s depois disso. Nenhuma fase domina sozinha: a detecção foi a maior das duas primeiras em 2 réplicas, o agendamento em 3, e 1 empatou. Juntas, elas somam 23 a 41 s dos 29 a 47 s; a partida do pod, do `PodScheduled` até `Ready`, 5 a 16 s. Nessas três rodadas o p99 do k6 foi de 59 a 94 ms, sem erro, e a rodada 3 descartou 2 iterações.
- Nessas três rodadas, o p99 do k6 ficou em 76,6, 59,1 e 93,6 ms, sem nenhuma falha (0 de 54.000 requisições em cada), e a terceira descartou 2 iterações. Os números ficaram bem abaixo das cinco rodadas de 15/12, que tiveram mediana de 351 ms.
- Uma métrica mais próxima da carga, como requisições por segundo por pod via prometheus-adapter ou KEDA, é a alternativa quando o objetivo for medir capacidade de escala.

Reversão: trocar a métrica do HPA em `k8s/overlays/prod/hpa.yaml` ou acrescentar `limits.cpu` ao Deployment em `k8s/base/api-deployment.yaml`.
