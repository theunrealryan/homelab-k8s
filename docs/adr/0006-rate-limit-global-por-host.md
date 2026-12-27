# 0006. Rate limit global por host no Traefik

Status: Aceita

Data: 2026-12-08

> Atualizada depois: o valor ficou acima da capacidade medida. A 300 req/s, abaixo do limite, o p99 do k6 passou de 300 ms em 3 de 5 rodadas em 14/12 e em 1 de 5 em 20/12, com o HPA começando em 2 réplicas, e em 1 de 5 com 4 réplicas fixas ([HPA sob carga](../medicoes.md#hpa-sob-carga)). O limite corta uma enxurrada, mas não mantém o SLO de latência.

## Contexto

O load balancer do k3d repassa a conexão em L4 (nginx stream) e o Traefik não vê o IP do cliente. Um limite por IP trataria todo o tráfego como um cliente só, de forma implícita. O teste de HPA do prod foi medido a 300 req/s.

## Decisão

`Middleware` RateLimit do Traefik em cada ambiente, com média de 400 req/s, burst de 200 e `sourceCriterion.requestHost`: um balde por host, ou seja, um por ambiente. O valor fica acima dos 300 req/s do teste de HPA, que continua válido.

## Alternativas

- Limite por IP do cliente: não adotado porque o load balancer do k3d repassa a conexão em L4 e o Traefik não vê o IP do cliente, então todo o tráfego contaria como um cliente só.
- Redis para compartilhar o balde entre réplicas do Traefik: o middleware suporta, e só seria necessário com mais de uma réplica.

## Consequências

- A 800 req/s no dev, o excedente voltou 429 nas 3 rodadas; a 300 req/s, nenhum 429 ([números](../seguranca.md#entrada)).
- O valor de 400 não saiu da capacidade medida. Ele fica acima dos 300 req/s do teste de HPA, em que o p99 já passou de 300 ms em 3 de 5 rodadas em 14/12 e em 1 de 5 em 20/12, e a latência entre 300 e 800 req/s não foi medida no cluster. Em contêineres, sem Traefik, uma réplica satura entre 250 e 300 req/s na página de 50 tarefas e duas atenderam 500 ([Capacidade por réplica](../medicoes.md#capacidade-por-réplica)). Baixar o limite para perto da capacidade trocaria lentidão por 429, que conta contra a disponibilidade.
- O limite corta o que passa de 400 req/s por ambiente, não o tráfego de um cliente específico: um cliente barulhento consome o balde de todos, e variar o `Host` (maiúsculas ou porta) abre outro balde.
- Por isso o 429 conta como erro no SLO de disponibilidade e fica fora da razão de latência ([SLOs](../observabilidade.md#slos)): uma recusa do balde compartilhado é falha para quem a recebe.
- O estado fica em memória numa réplica do Traefik. Com mais réplicas, cada uma teria o próprio balde; o compartilhamento exigiria o Redis que o middleware suporta.
- Um limite por cliente exige um load balancer que preserve o IP do cliente até o Traefik.

Reversão: tirar `api-ratelimit.yaml` da `k8s/base/kustomization.yaml` e o nome dele da anotação `router.middlewares` dos overlays e do `IngressRoute` em `k8s/components/tls/redirect.yaml` (um nome que não existe faz a rota responder 404), ou trocar o `sourceCriterion` por um critério de IP quando o load balancer preservar o IP do cliente.
