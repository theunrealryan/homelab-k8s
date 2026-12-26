# Runbook: cluster kubeadm

Vale para um cluster kubeadm com um control plane e o etcd em static pod nele, como o do [`cluster/kubeadm/`](../kubeadm.md). São dois procedimentos: [subir de minor](#subir-de-minor) e [restaurar o etcd](#restaurar-o-etcd). O workflow `kubeadm-drill` ensaia os dois em duas VMs descartáveis ([ensaio](#ensaio)).

Os comandos rodam como root no nó indicado, com `export KUBECONFIG=/etc/kubernetes/admin.conf` no control plane. O `kubectl` precisa estar a no máximo uma minor do apiserver.

| Valor | Exemplo |
| --- | --- |
| `<VERSAO>` e `<MINOR>` | `1.36.8` e `1.36` |
| `<CP>` e `<WORKER>` | `kcp` e `kw1` |
| `<COPIA>` | `/var/backups/etcd/<nome>.db` |

Os nós não têm `etcdctl` nem `etcdutl`, mas a imagem do etcd tem os dois e já está no control plane. Esta função roda qualquer um deles, com a API no ar ou não:

```bash
install -d -m 0700 /var/backups/etcd /etc/kubernetes/manifests-parados
etcd_tool() {
  local image
  image=$(cat /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/manifests-parados/etcd.yaml 2>/dev/null | sed -n 's/^ *image: *//p')
  ctr -n k8s.io run --rm --net-host \
    --mount type=bind,src=/etc/kubernetes/pki/etcd,dst=/etc/kubernetes/pki/etcd,options=rbind:ro \
    --mount type=bind,src=/var/backups/etcd,dst=/var/backups/etcd,options=rbind:rw \
    --mount type=bind,src=/var/lib/etcd,dst=/var/lib/etcd,options=rbind:rw \
    "$image" "etcd-tool-$(date +%s)" "$@"
}
```

## Snapshot

No `<CP>`:

```bash
etcd_tool etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/healthcheck-client.crt --key=/etc/kubernetes/pki/etcd/healthcheck-client.key \
  snapshot save <COPIA>
sha256sum <COPIA> > <COPIA>.sha256
etcd_tool etcdutl snapshot status <COPIA> -w table
```

O arquivo contém todos os Secrets do cluster. Cifre-o antes de tirar do nó e leve o `.sha256` junto. Ele não contém os certificados: sem o `/etc/kubernetes/pki` do mesmo cluster, o restore em outra máquina não basta.

## Subir de minor

Uma minor por vez, control plane antes do worker ([kubeadm upgrade](https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/), [nós Linux](https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/upgrading-linux-nodes/)). Antes, confira se a versão do Calico [lista a minor nova](https://docs.tigera.io/calico/latest/getting-started/kubernetes/requirements) e tire um [snapshot](#snapshot). A v3.33 lista a 1.35, a 1.36 e a 1.37, então o CNI não muda.

O `--delete-emptydir-data` dos `drain` abaixo apaga o conteúdo dos volumes `emptyDir` dos pods despejados. Antes de começar, confira que nenhum pod guarda ali um dado que faça falta.

No `<CP>`:

```bash
sed -i 's|/v[0-9.]*/deb/|/v<MINOR>/deb/|' /etc/apt/sources.list.d/kubernetes.list
apt-mark unhold kubeadm && apt-get update && apt-get install -y 'kubeadm=<VERSAO>-*' && apt-mark hold kubeadm
kubeadm upgrade plan v<VERSAO>
kubeadm upgrade apply v<VERSAO>
kubectl -n kube-system rollout status daemonset/kube-proxy
```

Confira as [regras do Service](#regras-do-service-antes-do-drain) e siga:

```bash
kubectl drain <CP> --ignore-daemonsets --delete-emptydir-data
apt-mark unhold kubelet kubectl && apt-get install -y 'kubelet=<VERSAO>-*' 'kubectl=<VERSAO>-*' && apt-mark hold kubelet kubectl
systemctl daemon-reload && systemctl restart kubelet
until kubectl wait --for=jsonpath='{.status.nodeInfo.kubeletVersion}'=v<VERSAO> node/<CP> --timeout=5s; do sleep 1; done
kubectl wait --for=condition=Ready node/<CP> --timeout=180s
kubectl uncordon <CP>
```

No `<WORKER>`, com os `kubectl` de onde houver kubeconfig:

```bash
sed -i 's|/v[0-9.]*/deb/|/v<MINOR>/deb/|' /etc/apt/sources.list.d/kubernetes.list
apt-mark unhold kubeadm kubectl && apt-get update && apt-get install -y 'kubeadm=<VERSAO>-*' 'kubectl=<VERSAO>-*' && apt-mark hold kubeadm kubectl
kubeadm upgrade node
kubectl -n kube-system rollout restart daemonset/kube-proxy
kubectl -n kube-system rollout status daemonset/kube-proxy
```

Confira de novo as [regras do Service](#regras-do-service-antes-do-drain) e siga:

```bash
kubectl drain <WORKER> --ignore-daemonsets --delete-emptydir-data
apt-mark unhold kubelet && apt-get install -y 'kubelet=<VERSAO>-*' && apt-mark hold kubelet
systemctl daemon-reload && systemctl restart kubelet
until kubectl wait --for=jsonpath='{.status.nodeInfo.kubeletVersion}'=v<VERSAO> node/<WORKER> --timeout=5s; do sleep 1; done
kubectl wait --for=condition=Ready node/<WORKER> --timeout=180s
kubectl uncordon <WORKER>
kubectl get nodes
```

O que esperar:

- A API some duas vezes no control plane: no `kubeadm upgrade apply`, que troca o etcd e o apiserver, e de novo quando o kubelet novo recria os static pods. Logo depois de voltar ela pode responder `Forbidden` ao `admin.conf` por alguns segundos; repita o comando.
- Com um worker só, o que não tolera o taint do control plane fica fora do ar enquanto ele está drenado. Uma aplicação com 2 réplicas, uma em cada nó, e um PodDisruptionBudget com `minAvailable: 1` não parou.
- O `apply` renova os certificados do control plane.

### Regras do Service antes do drain

Os `rollout` do kube-proxy e esta conferência não estão na página oficial. O `rollout status` só espera o pod ficar disponível, e o kube-proxy pode estar disponível com regras antigas ([medida](#regras-de-service-atrasadas)). Comparar as regras com os endpoints também não basta: enquanto nenhum endpoint muda, regra antiga e regra nova são iguais. Por isso a conferência cria um Service e espera ele aparecer no iptables:

```bash
kubectl create service clusterip regras --tcp=80:80
```

Rode em cada nó e espere terminar:

```bash
until iptables-save -t filter | grep -q 'default/regras:'; do sleep 1; done
```

Depois apague o Service com `kubectl delete service regras`. Vale para o kube-proxy no modo iptables, o deste cluster.

## Restaurar o etcd

Segue a [recomendação do Kubernetes](https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/#restoring-an-etcd-cluster): parar o apiserver, restaurar e só então religar, reiniciando também scheduler, controller-manager e kubelet. O `--bump-revision` com `--mark-compacted` vem da [documentação do etcd](https://etcd.io/docs/v3.6/op-guide/recovery/#restoring-with-revision-bump): sem eles a revisão volta no tempo e os controllers podem seguir com cache velho.

Não deixe o etcd subir com o diretório vazio. Ele cria um cluster novo, a API responde e os kubelets param as aplicações, porque nenhum pod consta mais para o nó. Se o disco do etcd se perdeu, tire os manifestos antes de qualquer outra coisa:

```bash
mv /etc/kubernetes/manifests/*.yaml /etc/kubernetes/manifests-parados/
pgrep -af '^(etcd|kube-apiserver|kube-controller-manager|kube-scheduler) '
```

Espere o `pgrep` não listar nada e confira a cópia antes de mexer no diretório do etcd:

```bash
sha256sum -c <COPIA>.sha256
etcd_tool etcdutl snapshot status <COPIA> -w table
```

Se algum dos dois falhar, pare e use outra cópia. Com a cópia boa, guarde o diretório atual, se ele ainda existir, e restaure:

```bash
mv /var/lib/etcd/member "/var/lib/etcd-member-$(date +%Y%m%d-%H%M%S)"
flag() { sed -n "s/^ *- --$1=//p" /etc/kubernetes/manifests-parados/etcd.yaml; }
etcd_tool etcdutl snapshot restore <COPIA> --data-dir /var/lib/etcd \
  --name "$(flag name)" --initial-cluster "$(flag initial-cluster)" \
  --initial-advertise-peer-urls "$(flag initial-advertise-peer-urls)" \
  --bump-revision 1000000000 --mark-compacted
```

Só religue se o restore terminou sem erro; senão o etcd sobe vazio:

```bash
mv /etc/kubernetes/manifests-parados/*.yaml /etc/kubernetes/manifests/
systemctl restart kubelet
```

Reinicie o kubelet também em cada worker e confira com `kubectl get --raw=/readyz` e `kubectl get nodes`. O `etcd-member-<data>` também contém os Secrets; apague-o quando não precisar mais voltar a ele.

O que muda depois do restore:

- Objeto criado depois do snapshot não existe mais. O pod dele segue rodando enquanto a API está fora, e o kubelet o encerra quando ela volta.
- Pod que estava no snapshot não reinicia.
- Dado de aplicação em volume não volta no tempo: o etcd só guarda os objetos do Kubernetes.
- Se o `admin.conf` responder `Forbidden` para tudo, o etcd subiu vazio: a permissão dele é um ClusterRoleBinding, que mora no etcd. O `/etc/kubernetes/super-admin.conf` não depende disso.

O ensaio restaura um snapshot tirado já na 1.36. Restaurar um snapshot da 1.35 com os manifestos na 1.36 não foi ensaiado.

## Ensaio

O `tests/kubeadm/cluster.sh` executa os trechos do próprio `up.sh`, do cloud-init ao `netpol-check.sh`, e troca só o VirtualBox por QEMU com KVM: as mesmas duas VMs de 1 vCPU e 2560 MiB, com NAT, rede host-only e o overlay dev. Depois o `upgrade.sh` e o `etcd.sh` fazem os procedimentos acima com sondas a cada 0,2 s. Os scripts recusam rodar fora de um runner hospedado do GitHub.

| Medida | [Rodada 1](https://github.com/theunrealryan/homelab-k8s/actions/runs/51900811952/attempts/1) | [Rodada 2](https://github.com/theunrealryan/homelab-k8s/actions/runs/51900811952/attempts/2) | [Rodada 3](https://github.com/theunrealryan/homelab-k8s/actions/runs/51903535946) | [Rodada 4](https://github.com/theunrealryan/homelab-k8s/actions/runs/51905907348) |
| --- | --- | --- | --- | --- |
| apiserver e kubelet dos dois nós | v1.35.12 para v1.36.8 | v1.35.12 para v1.36.8 | v1.35.12 para v1.36.8 | v1.35.12 para v1.36.8 |
| etcd | 3.6.6 para 3.6.8 | 3.6.6 para 3.6.8 | 3.6.6 para 3.6.8 | 3.6.6 para 3.6.8 |
| `kubeadm upgrade apply` | 173,4 s | 174,0 s | 182,4 s | 167,2 s |
| Sem API no upgrade inteiro (maior buraco) | 140,4 s (72,3 s) | 121,6 s (75,5 s) | 141,2 s (65,1 s) | 142,8 s (116,9 s) |
| Aplicação com 2 réplicas no upgrade | 1.759 requisições, 0 falhas, maior buraco de 0,4 s | 1.384 requisições, 0 falhas, maior buraco de 0,4 s | 1.781 requisições, 0 falhas, maior buraco de 0,4 s | 1.598 requisições, 0 falhas, maior buraco de 0,3 s |
| `tasks-api`, 1 réplica, só cabe no worker | 81 falhas em 1.661, 34,9 s fora | 80 falhas em 1.272, 38,8 s fora | 81 falhas em 1.659, 39,2 s fora | 101 falhas em 1.505, 37,9 s fora |
| `etcdutl snapshot restore` | 0,9 s | 1,3 s | 1,4 s | 0,9 s |
| API de volta, a partir do início do restore | 6,1 s | 8,6 s | 9,7 s | 6,0 s |
| API de volta, a partir da perda | 39,6 s | 42,8 s | 44,5 s | 39,8 s |
| Aplicações durante a perda e o restore | 0 falhas | 0 falhas | 0 falhas | 0 falhas |
| Pod criado depois do snapshot encerrado, a partir da volta da API | 0,7 s | 0,9 s | 1,1 s | 0,7 s |
| Deployment escalado de 2 para 3, a partir da volta da API | 20,3 s | 21,4 s | 18,6 s | 21,4 s |
| Revisão do etcd antes da perda e depois do restore | 2762 e 1000002897 | 2686 e 1000002819 | 2857 e 1000002985 | 2732 e 1000002867 |
| Etcd vazio, sem restore: aplicação parada pelo kubelet | 0,9 s depois da API | 0,9 s depois da API | 1,6 s depois da API | 0,8 s depois da API |

O tempo sem API é a soma dos períodos em que o `/readyz` não respondeu 200, visto de fora das VMs. O maior buraco do `apply` cai na troca do etcd. No [log do kubelet](https://github.com/theunrealryan/homelab-k8s/actions/runs/51866894692), o pedido para apagar o mirror pod do etcd antigo falha por timeout depois de 34 s, porque passa pela API, que está sem etcd. Estes tempos valem para um control plane só.

As rodadas 1 a 3 são de antes da conferência das regras e da cópia. Na rodada 4, o Service de teste apareceu no iptables dos dois nós em 1,2 s antes do drain do `<CP>` e em 1,5 s antes do drain do `<WORKER>`.

O ensaio reprova se a aplicação com 2 réplicas passar de 3 s sem responder no upgrade, ou se ela ou a `tasks-api` passar disso entre a perda do etcd e o fim das conferências. Numa [rodada anterior](https://github.com/theunrealryan/homelab-k8s/actions/runs/51871130464), a `tasks-api` perdeu 1 de 341 requisições nesse intervalo, com 1,2 s fora.

Quatro controles reprovam o ensaio se ele deixar de provar alguma coisa:

- a conferência do restore roda também antes da perda, quando B existe, e no fim com o etcd vazio, quando A sumiu; nas duas tem de reprovar;
- um snapshot com 4 KiB trocados tem de ser recusado pelo `sha256sum -c` e pelo `etcdutl snapshot restore`, com o diretório do etcd ainda no lugar;
- a mesma sonda que não viu falha na aplicação tem de registrar a queda dela com o etcd vazio;
- as sondas da API e da `tasks-api`, que só tem réplica no worker, têm de registrar a parada delas no upgrade.

### Regras de Service atrasadas

Seguindo só a página oficial, a aplicação com 2 réplicas perdeu requisições em 3 de 33 upgrades. No pior, ficou [8,7 s seguidos sem responder](https://github.com/theunrealryan/homelab-k8s/actions/runs/51868546910/attempts/2). Em 12 desses 33 o ensaio gravou, a cada segundo, os endpoints na API e as regras de iptables no `<CP>`. A tabela compara com 12 upgrades que já tinham os `rollout` do kube-proxy, ainda sem a conferência das regras:

| | [Sem os `rollout`](https://github.com/theunrealryan/homelab-k8s/actions/runs/51897459873) | [Com os `rollout`](https://github.com/theunrealryan/homelab-k8s/actions/runs/51899374589) |
| --- | --- | --- |
| Drain do `<CP>`: maior atraso das regras | 19 s | 2 s |
| Drain do `<WORKER>`: maior atraso das regras | 34 s | 6 s |
| Drain do `<WORKER>`: upgrades com atraso de 9 s ou mais | 5 de 12 | 0 de 12 |
| Upgrades com requisição perdida | 1 de 12 (6 falhas) | 0 de 12 |

Das três perdas, só a dessas 12 tem o rastro completo (job `drill (2)`). Foi no drain do `<CP>`, com o kube-proxy sendo trocado depois do `apply`: o pod saiu dos endpoints às 04:42:58, as falhas começaram às 04:43:08, o kube-proxy novo iniciou às 04:43:14 e as regras mudaram às 04:43:17. Nos cinco atrasos do drain do `<WORKER>`, depois do restart do kubelet do `<CP>`, nenhuma requisição se perdeu.

Com perda em 3 de 33, 12 upgrades sem perda podem ser acaso e não provam a correção. O que mudou de forma medida foi o atraso das regras. O pod de teste atende por 10 s depois do pedido de remoção, então um atraso mais curto não aparece como falha.
