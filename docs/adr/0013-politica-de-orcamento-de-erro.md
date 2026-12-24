# 0013. Política de orçamento de erro do prod

Status: Aceita

Data: 2026-12-14

> Atualizada depois: o 499, de cliente que desiste antes da resposta, e o 429 do rate limit passaram a contar como erro de disponibilidade e saíram da razão de latência ([SLOs](../observabilidade.md#slos)). Com isso, um cliente que desiste cedo demais também gasta o orçamento de disponibilidade; a série `code="499"` do `traefik_router_requests_total` separa essa parte dos 5xx. O passo de [promoção](../entrega.md#promover-de-dev-para-prod) passou a rodar `scripts/slo-gate.sh`, que sai com erro se houver queima rápida disparada no prod, a menos que `SLO_GATE_REASON` registre a correção, e mostra a queima lenta sem bloquear, e a volta para a revisão anterior é seguida do PR que reverte a promoção. Sem a coleta do Traefik, ou sem requisição do prod medida por ele, o script também sai com erro, e o `SLO_GATE_REASON` não vale: ele libera a correção de uma queima vista, e sem dado não dá para ver se há queima.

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
- Em 15/12/2026, a regra "Meta violada sem defeito" foi aplicada às rodadas de 300 req/s, e a meta de 300 ms continua. O SLO é uma razão sobre o tráfego de 30 dias; a rodada de 180 s do k6, um degrau de 10 para 300 req/s, é um teste de estresse da elasticidade. As duas séries de 14/12 e 15/12 separam capacidade de elasticidade, e só elas se comparam, porque rodaram uma depois da outra: com 4 réplicas prontas desde o início, o p99 ficou abaixo de 300 ms em 4 de 5 rodadas (mediana 234 ms); com o HPA começando em 2, em 2 de 5 (mediana 351 ms), com as réplicas 3 e 4 prontas de 36 a 91 s depois do degrau. As faixas das duas séries se sobrepõem, e cinco rodadas por série não as separam com folga. A conferência por cinco rodadas foi repetida em 20/12/2026 com o HPA começando em 2 e a verificação de imagem na admissão: o p99 mediano foi 49,1 ms e só a primeira rodada passou de 300 ms (2,17 s, com 779 iterações descartadas), com as réplicas 3 e 4 prontas de 31 a 60 s depois do degrau, ou 61 a 90 s depois do início do k6; o degrau começa 30 s depois do início do k6, e as duas séries contam o tempo a partir dele ([HPA sob carga](../medicoes.md#cinco-rodadas-em-2012-com-a-verificação-de-imagem)). O p99 mediano de 351 ms (14/12) para 49,1 ms (20/12) não se lê como efeito de uma configuração: o HPA e o `hpa.js` não mudaram, mas a imagem da API mudou entre os dois dias e o estado do host não foi controlado, e essas causas não foram separadas. Dentro de cada série o p99 varia mais de uma ordem de grandeza com a mesma configuração, e esse ruído do host domina a diferença entre dias. Por isso a ADR compara séries só dentro do mesmo período. Com o HPA começando em 2, o p99 passou da meta em 3 de 5 rodadas em 14/12 e em 1 de 5 em 20/12; a meta de 300 ms continua nos dois casos, sem uma meta mais frouxa nem `minReplicas` igual ao máximo, que tiraria o HPA do teste. A [ADR 0004](0004-hpa-por-cpu-sem-limite-de-cpu.md) registra o tempo de cada fase do scale-up e, sem data, a alternativa da métrica de requisições por pod.
- A queda simulada de 14/12/2026 (API do prod em zero réplicas a 20 req/s) é o tipo de teste que fica fora do congelamento: ela está registrada em [SLOs](../observabilidade.md#slos) com horário e resultado.

Reversão: retirar esta ADR. Os alertas e as regras de gravação continuam iguais.
