# 0013. Política de orçamento de erro do prod

Status: Aceita

Data: 2026-12-14

> Atualizada depois: o 499, de cliente que desiste antes da resposta, e o 429 do rate limit passaram a contar como erro de disponibilidade e saíram da razão de latência ([SLOs](../observabilidade.md#slos)). Com isso, um cliente que desiste cedo demais também gasta o orçamento de disponibilidade; a série `code="499"` do `traefik_router_requests_total` separa essa parte dos 5xx. O passo de [promoção](../entrega.md#promover-de-dev-para-prod) passou a rodar `scripts/slo-gate.sh`, que sai com erro se houver queima rápida disparada no prod, a menos que `SLO_GATE_REASON` registre a correção, e mostra a queima lenta sem bloquear, e a volta para a revisão anterior é seguida do PR que reverte a promoção. Sem a coleta do Traefik, ou sem requisição do prod medida por ele, o script também sai com erro, e o `SLO_GATE_REASON` não vale: ele libera a correção de uma queima vista, e sem dado não dá para ver se há queima.

> Atualizada depois (26/12/2026): a [sonda do prod](../observabilidade.md#sonda-do-prod) faz um `GET /ready` a cada 30 s, 2.880 por dia. Com quase nenhuma visita, os dois SLOs passam a medir quase só ela.
>
> | Consulta com mínimo de 50 requisições | Sonda na janela | Efeito |
> | --- | --- | --- |
> | `...BurnFast`, par de 1 h, e o `slo-gate.sh` | 120 | Mínimo atingido em 25 min. O aviso de pouco tráfego do gate some |
> | `...BurnFast`, par de 6 h, e o `slo-gate.sh` | 720 | Mínimo atingido em 25 min |
> | `...BurnSlow`, 1 dia | 2.880 | Mínimo atingido em 25 min |
>
> O mínimo deixa de segurar os alertas, e quem segura é o tamanho da amostra: só com a sonda, o par de 1 h pede 9 falhas em 120, e o de 6 h, 22 em 720. O gate sem alerta passa a dizer que o `/ready` respondeu, e não que as outras rotas funcionam. As falhas de quem visita se diluem nos 200 da sonda: com todas as visitas falhando e o `/ready` em 200, abaixo de cerca de 9,3 visitas por hora o par de 1 h não dispara, abaixo de 3,7 o de 6 h também não, e abaixo de 1,8 nem o lento.
>
> Numa queda completa, depende de onde o caminho quebra:
>
> | O que cai | `TasksApiProbeFailing` | `...AvailabilityBudgetBurnFast` |
> | --- | --- | --- |
> | API ou Postgres, com o Traefik respondendo 503 | 2 min depois da primeira sonda com erro | 7 min depois da última resposta boa, só com a sonda de tráfego e as 6 h anteriores sem erro |
> | Ingress do prod | O mesmo | Não dispara: sem router, o Traefik responde 404 fora da métrica do prod |
> | Traefik | O mesmo | Não dispara: não há métrica. O `TraefikMetricsDown` dispara aos 5 min |
>
> Os tempos da primeira linha e a falta de alerta de SLO na segunda, por 1 h, estão em `tests/prometheus/probe.test.yml`, e as [medições no cluster](../observabilidade.md#sonda-do-prod) deram 148 s sem o Ingress e 126 s sem o Traefik. O alerta da sonda não entra na regra de congelamento desta ADR, e o `slo-gate.sh` não o consulta.

## Contexto

O `tasks-prod` tem dois SLOs em 30 dias, medidos no Traefik: disponibilidade de 99,5% e 99% das respostas fora de 5xx em até 300 ms. Os alertas de burn rate já existem e foram testados. Faltava dizer o que acontece quando eles disparam.

As metas não vêm de usuário nem de contrato, porque o prod só recebe tráfego de teste. Foram conferidas contra o que se mediu no próprio cluster:

- Latência: a rodada de 300 req/s por 180 s, a maior carga medida, deixou 0,74% de requisições acima de 300 ms na janela de 1 h, abaixo do orçamento de 1%. As cinco rodadas seguintes não confirmaram essa folga (ver Consequências).
- Disponibilidade: três rodadas de `rollout restart` sob carga com `preStop` tiveram 0 erro em 11.252 requisições; sem o `preStop`, 989 (8,8%). A meta de 99,5% acomoda os rollouts como estão e acusaria a volta de um rollout sem drenagem.

Em tempo, com tráfego constante, o orçamento de 30 dias equivale a 3,6 h de queda total na disponibilidade (0,5% de 720 h) e a 7,2 h de lentidão total na latência (1% de 720 h).

O Prometheus guarda 3 dias, então o orçamento restante do mês não é calculado.

## Decisão

- **`...BudgetBurnFast` (`critical`):** nenhuma promoção para o prod até o alerta resolver, exceto a correção ou a volta para a revisão anterior (sync do Argo CD na revisão anterior). O PR da correção traz uma seção curta com a linha do tempo, a causa, o que detectou e a ação.
- **`...BudgetBurnSlow` (`warning`):** a causa é investigada antes da próxima promoção. A promoção segue se a causa for conhecida e não estiver no que vai ser promovido.
- **Testes que queimam orçamento de propósito** (queda simulada, carga no prod) são registrados no PR ou em [Medições](../medicoes.md) e [SLOs](../observabilidade.md#slos), com o horário, e não acionam a regra acima.
- **Meta violada sem defeito:** se uma rodada medida passa da meta sem bug, a meta muda num PR com a medição. O alerta não é silenciado.
- **Gatilho:** a regra age sobre os alertas de queima, não sobre o orçamento restante dos 30 dias, que a retenção de 3 dias não permite calcular.

## Alternativas

- Alertas sem consequência: não adotada, porque um alerta que não muda nenhuma decisão vira ruído.
- Congelar pelo orçamento restante em 30 dias: exigiria 30 dias de retenção ou um armazenamento de longo prazo só para duas séries. Não adotada enquanto o prod recebe só tráfego de teste.

## Consequências

- O congelamento é uma regra de operação. O `scripts/slo-gate.sh` do passo de promoção a confere, mas o sync do prod é manual ([ADR 0008](0008-argo-cd-so-no-prod-com-sync-manual.md)) e nada no Argo CD impede um sync com alerta disparado.
- A meta de latência tinha sido conferida contra uma rodada só. Nas cinco rodadas seguintes a 300 req/s (14/12), o p99 do k6 passou de 300 ms em três, e o `BurnSlow` de latência disparou. Daqui em diante, a conferência de uma meta usa a mediana de cinco rodadas ([HPA sob carga](../medicoes.md#cinco-rodadas-com-o-liveness-atual)).
- Em 15/12/2026, a regra "Meta violada sem defeito" foi aplicada às rodadas de 300 req/s, e a meta de 300 ms continua. O SLO é uma razão sobre o tráfego de 30 dias; a rodada de 180 s do k6, um degrau de 10 para 300 req/s, é um teste de estresse da elasticidade. Em 14/12, com o HPA começando em 2, a mediana do p99 foi 351 ms, acima da meta; na série seguinte, com 4 réplicas prontas desde o início, foi 234 ms ([comparação das séries](../medicoes.md#cinco-rodadas-com-4-réplicas-desde-o-início)). A meta não foi afrouxada, e o `minReplicas` não subiu até o máximo, o que tiraria o HPA do teste. Em 20/12, de novo com o HPA começando em 2, a mediana foi 49,1 ms ([rodadas de 20/12](../medicoes.md#cinco-rodadas-em-2012-com-a-verificação-de-imagem)). A imagem da API e o estado do host mudaram entre os dias, então a queda não se atribui a uma configuração. A alternativa de escalar por requisições por pod está na [ADR 0004](0004-hpa-por-cpu-sem-limite-de-cpu.md), sem data.
- A queda simulada de 14/12/2026 (API do prod em zero réplicas a 20 req/s) é o tipo de teste que fica fora do congelamento: ela está registrada em [SLOs](../observabilidade.md#slos) com horário e resultado.

Reversão: retirar esta ADR. Os alertas e as regras de gravação continuam iguais.
