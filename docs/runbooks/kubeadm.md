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
etcd_tool etcdutl snapshot status <COPIA> -w table
```

O arquivo contém todos os Secrets do cluster. Cifre-o antes de tirar do nó. Ele não contém os certificados: sem o `/etc/kubernetes/pki` do mesmo cluster, o restore em outra máquina não basta.

## Subir de minor

Uma minor por vez, control plane antes do worker ([kubeadm upgrade](https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/), [nós Linux](https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/upgrading-linux-nodes/)). Antes, confira se a versão do Calico [lista a minor nova](https://docs.tigera.io/calico/latest/getting-started/kubernetes/requirements) e tire um [snapshot](#snapshot). A v3.33 lista a 1.35, a 1.36 e a 1.37, então o CNI não muda.

No `<CP>`:

```bash
sed -i 's|/v[0-9.]*/deb/|/v<MINOR>/deb/|' /etc/apt/sources.list.d/kubernetes.list
apt-mark unhold kubeadm && apt-get update && apt-get install -y 'kubeadm=<VERSAO>-*' && apt-mark hold kubeadm
kubeadm upgrade plan v<VERSAO>
kubeadm upgrade apply v<VERSAO>
kubectl -n kube-system rollout status daemonset/kube-proxy
kubectl drain <CP> --ignore-daemonsets --delete-emptydir-data
apt-mark unhold kubelet kubectl && apt-get install -y 'kubelet=<VERSAO>-*' 'kubectl=<VERSAO>-*' && apt-mark hold kubelet kubectl
systemctl daemon-reload && systemctl restart kubelet
kubectl uncordon <CP>
kubectl -n kube-system rollout restart daemonset/kube-proxy
kubectl -n kube-system rollout status daemonset/kube-proxy
```

Os `rollout` do kube-proxy não estão na página oficial. Quando o `apply` termina, o kube-proxy ainda está sendo trocado. Quando o kubelet do `<CP>` reinicia, a API cai de novo, e o kube-proxy pode levar dezenas de segundos para voltar a receber mudanças. Nos dois casos ele mantém as regras antigas. Um `drain` nesse intervalo deixa o Service apontando para pods que já morreram ([medida](#kube-proxy-atrasado-depois-que-a-api-volta)).

No `<WORKER>`, com o `drain` e o `uncordon` de onde houver kubeconfig:

```bash
sed -i 's|/v[0-9.]*/deb/|/v<MINOR>/deb/|' /etc/apt/sources.list.d/kubernetes.list
apt-mark unhold kubeadm kubectl && apt-get update && apt-get install -y 'kubeadm=<VERSAO>-*' 'kubectl=<VERSAO>-*' && apt-mark hold kubeadm kubectl
kubeadm upgrade node
kubectl drain <WORKER> --ignore-daemonsets --delete-emptydir-data
apt-mark unhold kubelet && apt-get install -y 'kubelet=<VERSAO>-*' && apt-mark hold kubelet
systemctl daemon-reload && systemctl restart kubelet
kubectl uncordon <WORKER>
```

O que esperar:

- A API some duas vezes no control plane: no `kubeadm upgrade apply`, que troca o etcd e o apiserver, e de novo quando o kubelet novo recria os static pods. Logo depois de voltar ela pode responder `Forbidden` ao `admin.conf` por alguns segundos; repita o comando.
- Com um worker só, o que não tolera o taint do control plane fica fora do ar enquanto ele está drenado. Uma aplicação com 2 réplicas, uma em cada nó, e um PodDisruptionBudget com `minAvailable: 1` não parou.
- O `apply` renova os certificados do control plane.

## Restaurar o etcd

Segue a [recomendação do Kubernetes](https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/#restoring-an-etcd-cluster): parar o apiserver, restaurar e só então religar, reiniciando também scheduler, controller-manager e kubelet. O `--bump-revision` com `--mark-compacted` vem da [documentação do etcd](https://etcd.io/docs/v3.6/op-guide/recovery/#restoring-with-revision-bump): sem eles a revisão volta no tempo e os controllers podem seguir com cache velho.

Não deixe o etcd subir com o diretório vazio. Ele cria um cluster novo, a API responde e os kubelets param as aplicações, porque nenhum pod consta mais para o nó. Se o disco do etcd se perdeu, tire os manifestos antes de qualquer outra coisa:

```bash
mv /etc/kubernetes/manifests/*.yaml /etc/kubernetes/manifests-parados/
pgrep -af '^(etcd|kube-apiserver|kube-controller-manager|kube-scheduler) '
```

Espere o `pgrep` não listar nada e restaure:

```bash
flag() { sed -n "s/^ *- --$1=//p" /etc/kubernetes/manifests-parados/etcd.yaml; }
rm -rf /var/lib/etcd/member
etcd_tool etcdutl snapshot restore <COPIA> --data-dir /var/lib/etcd \
  --name "$(flag name)" --initial-cluster "$(flag initial-cluster)" \
  --initial-advertise-peer-urls "$(flag initial-advertise-peer-urls)" \
  --bump-revision 1000000000 --mark-compacted
mv /etc/kubernetes/manifests-parados/*.yaml /etc/kubernetes/manifests/
systemctl restart kubelet
```

Reinicie o kubelet também em cada worker e confira com `kubectl get --raw=/readyz` e `kubectl get nodes`.

O que muda depois do restore:

- Objeto criado depois do snapshot não existe mais. O pod dele segue rodando enquanto a API está fora, e o kubelet o encerra quando ela volta.
- Pod que estava no snapshot não reinicia.
- Dado de aplicação em volume não volta no tempo: o etcd só guarda os objetos do Kubernetes.
- Se o `admin.conf` responder `Forbidden` para tudo, o etcd subiu vazio: a permissão dele é um ClusterRoleBinding, que mora no etcd. O `/etc/kubernetes/super-admin.conf` não depende disso.

## Ensaio

O `tests/kubeadm/cluster.sh` executa os trechos do próprio `up.sh`, do cloud-init ao `netpol-check.sh`, e troca só o VirtualBox por QEMU com KVM: as mesmas duas VMs de 1 vCPU e 2560 MiB, com NAT, rede host-only e o overlay dev. Depois o `upgrade.sh` e o `etcd.sh` fazem os procedimentos acima com sondas a cada 0,2 s. Os scripts recusam rodar fora de um runner hospedado do GitHub.

| Medida | [Rodada 1](https://github.com/theunrealryan/homelab-k8s/actions/runs/51900811952/attempts/1) | [Rodada 2](https://github.com/theunrealryan/homelab-k8s/actions/runs/51900811952/attempts/2) |
| --- | --- | --- |
| apiserver e kubelet dos dois nós | v1.35.12 para v1.36.8 | v1.35.12 para v1.36.8 |
| etcd | 3.6.6 para 3.6.8 | 3.6.6 para 3.6.8 |
| `kubeadm upgrade apply` | 173,4 s | 174,0 s |
| Sem API no upgrade inteiro (maior buraco) | 140,4 s (72,3 s) | 121,6 s (75,5 s) |
| Aplicação com 2 réplicas no upgrade | 1.759 requisições, 0 falhas, maior buraco de 0,4 s | 1.384 requisições, 0 falhas, maior buraco de 0,4 s |
| `tasks-api`, 1 réplica, só cabe no worker | 81 falhas em 1.661, 34,9 s fora | 80 falhas em 1.272, 38,8 s fora |
| `etcdutl snapshot restore` | 0,9 s | 1,3 s |
| API de volta, a partir do início do restore | 6,1 s | 8,6 s |
| API de volta, a partir da perda | 39,6 s | 42,8 s |
| Aplicações durante a perda e o restore | 0 falhas | 0 falhas |
| Pod criado depois do snapshot encerrado, a partir da volta da API | 0,7 s | 0,9 s |
| Deployment escalado de 2 para 3, a partir da volta da API | 20,3 s | 21,4 s |
| Revisão do etcd antes da perda e depois do restore | 2762 e 1000002897 | 2686 e 1000002819 |
| Etcd vazio, sem restore: aplicação parada pelo kubelet | 0,9 s depois da API | 0,9 s depois da API |

O tempo sem API é a soma dos períodos em que o `/readyz` não respondeu 200, visto de fora das VMs. O maior buraco do `apply` cai na troca do etcd. No [log do kubelet](https://github.com/theunrealryan/homelab-k8s/actions/runs/51866894692), o pedido para apagar o mirror pod do etcd antigo falha por timeout depois de 34 s, porque passa pela API, que está sem etcd. Estes tempos valem para um control plane só.

Quatro controles reprovam o ensaio se ele deixar de provar alguma coisa:

- a conferência do restore roda também antes da perda, quando B existe, e no fim com o etcd vazio, quando A sumiu; nas duas tem de reprovar;
- um snapshot com 4 KiB trocados tem de ser recusado pelo sha256;
- a mesma sonda que não viu falha na aplicação tem de registrar a queda dela com o etcd vazio;
- as sondas da API e da `tasks-api`, que só tem réplica no worker, têm de registrar a parada delas no upgrade.

### kube-proxy atrasado depois que a API volta

Seguindo só a página oficial, a aplicação com 2 réplicas perdeu requisições em 3 de 33 upgrades. O pior ficou [8,7 s seguidos sem responder](https://github.com/theunrealryan/homelab-k8s/actions/runs/51868546910/attempts/2). Em 12 deles o ensaio gravou, a cada segundo, os endpoints na API e as regras de iptables no `<CP>`:

| | Sem esperar o kube-proxy ([12 upgrades](https://github.com/theunrealryan/homelab-k8s/actions/runs/51897459873)) | Com os `rollout` do procedimento ([12 upgrades](https://github.com/theunrealryan/homelab-k8s/actions/runs/51899374589)) |
| --- | --- | --- |
| Maior atraso das regras em relação aos endpoints | 34 s | 6 s |
| Upgrades com atraso de 9 s ou mais | 6 | 0 |
| Upgrades com requisição perdida | 1 (6 falhas) | 0 |

O pod de teste continua atendendo por 10 s depois do pedido de remoção, então um atraso curto não aparece como falha.
