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
- No degrau de 10 para 300 req/s, as réplicas 3 e 4 ficaram prontas de 36 a 91 s depois do início da carga, e o p99 do k6 passou de 300 ms em 3 de 5 rodadas. Com as 4 réplicas prontas desde o início, passou em 1 de 5. A capacidade para 300 req/s existe; o atraso está em a CPU subir, o HPA reagir e o pod novo ficar pronto ([HPA sob carga](../../README.md#hpa-sob-carga)).
- Uma métrica mais próxima da carga, como requisições por segundo por pod via prometheus-adapter ou KEDA, é a alternativa quando o objetivo for medir capacidade de escala.

Reversão: trocar a métrica do HPA em `k8s/overlays/prod/hpa.yaml` ou acrescentar `limits.cpu` ao Deployment em `k8s/base/api-deployment.yaml`.
