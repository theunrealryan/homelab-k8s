# 0004. HPA por CPU, sem limite de CPU

Status: Aceita

Data: 2026-12-07

## Contexto

O prod tem HPA de 2 a 4 réplicas com alvo de 70% de CPU sobre um request de 100m. No prod, a API não tem limite de CPU, só de memória; no dev, o `LimitRange` aplica 1 CPU ([ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md)). Limite de CPU causa throttling por cota do CFS mesmo com CPU sobrando no nó.

## Decisão

Manter o HPA por CPU e não definir limite de CPU. O request de 100m funciona como sinal de escala, não como reserva de capacidade.

## Alternativas

- Limite de CPU na API: não adotado porque causa throttling por cota do CFS mesmo com CPU sobrando no nó.
- HPA por requisições por segundo, via prometheus-adapter ou KEDA: fica como alternativa para quando o objetivo for medir capacidade de escala.

## Consequências

- O alvo de 70% equivale a 70m de CPU por pod. Sem limite, pouca carga já passa disso, e o HPA chega ao máximo rápido.
- Todos os nós são containers na mesma máquina. Mais réplicas dão mais processos gunicorn para a mesma CPU física; a capacidade real não cresce na mesma proporção.
- Nas cinco rodadas de 20/12, as réplicas novas ficaram prontas de 31 a 60 s depois do degrau de 10 para 300 req/s; em 14/12, de 36 a 91 s. Em 20/12, a detecção do HPA foi a maior fase em 9 das 10 réplicas, e a verificação de imagem na admissão ([ADR 0010](0010-verificacao-de-imagem-no-prod.md)) foi a segunda em 8 ([fases do scale-up](../medicoes.md#fases-do-scale-up)).
- O `migrate` e o `api` usam a mesma imagem, e o policy-controller a verifica duas vezes em série, sem cache ([leitura do código](../medicoes.md#por-que-a-mesma-imagem-é-verificada-duas-vezes)). Duas formas de encurtar o atraso ficaram de fora. Encurtar a detecção do HPA exigiria recriar o cluster local com `--kube-controller-manager-arg` e trocar o metrics-server empacotado do K3s, que tem resolução de 15 s. Tirar a migração do initContainer desfaria o motivo da [ADR 0005](0005-migrations-em-initcontainer.md), e a meta de p99 abaixo de 300 ms foi atendida pela mediana das [cinco rodadas de 20/12](../medicoes.md#cinco-rodadas-em-2012-com-a-verificação-de-imagem). A mediana de 14/12 tinha sido 351 ms, e a diferença entre os dias não foi isolada.
- A decisão volta a ser revista se a mediana de cinco rodadas ficar acima de 300 ms, ou se uma versão do policy-controller trouxer cache de resultados configurável.

## Atualização de 2026-12-21: liveness na porta de métricas

O `GET /health` da liveness divide as 4 threads do gunicorn com o tráfego, e uma réplica saturada era reiniciada por estar lenta. A liveness passou para `GET /metrics` na porta `metrics`, servida por uma thread própria (`app/wsgi.py`), com os mesmos tempos (período 10 s, timeout 5 s, 6 falhas). A sonda nova não percebe as quatro threads de requisição presas com o processo vivo; nesse caso, só a readiness e os alertas agem, e o pod não é reiniciado. As rodadas com cada sonda estão em [Liveness na porta de métricas](../medicoes.md#liveness-na-porta-de-métricas-em-2112).

Reversão da atualização: voltar `httpGet` para `/health` na porta `http` em `k8s/base/api-deployment.yaml`.

Reversão: trocar a métrica do HPA em `k8s/overlays/prod/hpa.yaml` ou acrescentar `limits.cpu` ao patch de `resources` em `k8s/overlays/prod/kustomization.yaml`, que substitui o bloco inteiro da base.
