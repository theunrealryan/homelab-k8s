# Fontes dos diagramas

`arch.py` usa a biblioteca Python `diagrams` e `flow.dot` usa o `dot` do Graphviz. Os dois precisam do Graphviz instalado.
Dentro desta pasta, rode `pip install diagrams`, depois `python arch.py` (gera `../arquitetura.png`) e `dot -Tpng flow.dot -o ../fluxo-entrega.png`.
`OUT_DIR` muda a pasta de saída. `POSTGRES_OWN_IMAGE=0` desenha o Postgres oficial do Docker Hub em vez da imagem própria.
