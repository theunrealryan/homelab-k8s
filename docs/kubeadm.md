# Cluster kubeadm em VMs

[Voltar ao README](../README.md)

Um segundo cluster, com o mesmo overlay dev (K3s no k3d, kubeadm 1.35.12 aqui), em duas VMs do VirtualBox instaladas com kubeadm: `kcp` (control plane) e `kw1` (worker), com Calico, local-path e Traefik. Do overlay ficam de fora o component `tls` e o backup diário (o CronJob `postgres-backup` e o PVC `postgres-backups`): o cluster é de teste, e o CronJob precisa de um Secret e de um papel no banco que aqui não existem. O que está nesse Postgres some com o `down.sh`. Ele não substitui o k3d, que segue como o cluster do repositório. A decisão e as medições estão na [ADR 0015](adr/0015-cluster-kubeadm-em-vms.md).

Pré-requisitos:

- Windows 11 com Git Bash e VirtualBox 7.1.x. Os scripts recusam rodar fora do Git Bash.
- No `PATH`: `ssh`, `ssh-keygen`, `curl`, `openssl`, `gpg`, `sha256sum`, `kubectl`, `helm`, `python`, `awk`, `sed` e `cygpath` (o Git Bash traz a maioria). O `VBoxManage` é achado em `C:\Program Files\Oracle\VirtualBox` ou pela variável `VBOXMANAGE`.
- O adaptador host-only `VirtualBox Host-Only Ethernet Adapter` com o IP 192.168.56.1.
- Cerca de 6 GiB de RAM livre (abaixo disso o worker usa 2048 MiB em vez de 2560) e cerca de 11 GB de disco, mais 578 MB do OVA em cache.
- As portas 2222, 2223 e 8000 do `127.0.0.1` livres.

```bash
bash cluster/kubeadm/up.sh
bash cluster/kubeadm/down.sh
```

O `up.sh` baixa o OVA do Ubuntu 24.04 na primeira vez, sobe as VMs, instala o cluster, aplica o overlay dev, roda o smoke contra `http://192.168.56.11:30080` e testa um caminho negado e um permitido da NetworkPolicy. No fim ele imprime o caminho do kubeconfig, que fica em `cluster/kubeadm/.work/kubeconfig` (ignorado pelo Git). Use sempre `kubectl --kubeconfig cluster/kubeadm/.work/kubeconfig ...`, para não tocar no contexto do k3d. O `up.sh` levou de 466 a 627 s em seis execuções na 1.35 ([ADR 0015](adr/0015-cluster-kubeadm-em-vms.md)). O `down.sh` remove as VMs, mas só as que o `up.sh` criou (as VMs levam a marca `homelab/kubeadm` nos dados extras do VirtualBox).

Para desligar as VMs, rode `VBoxManage controlvm <vm> acpipowerbutton` em cada uma e espere o `VBoxManage list runningvms` ficar vazio. Depois de reiniciar o host, elas não sobem sozinhas. `VBoxManage startvm kcp --type headless` e o mesmo para `kw1` as religam, e os nós voltam Ready sem outro passo, cerca de 45 s depois do `startvm` (medido na [ADR 0015](adr/0015-cluster-kubeadm-em-vms.md#consequências)). O `prep-node.sh` desativa o cloud-init depois do provisionamento, então o reinício não procura a seed nem muda as chaves de host SSH. Se uma VM travar no boot (acontece com o VirtualBox sobre a WHP), desligue-a com `VBoxManage controlvm <vm> poweroff` e inicie de novo. Se o cluster não voltar, rode `down.sh` e `up.sh`.

Para levar um cluster que já existe para a minor seguinte, ou para trazer o etcd de volta de um snapshot, siga o [runbook](runbooks/kubeadm.md). O upgrade da 1.35.12 para a 1.36.8 foi ensaiado nas mesmas duas VMs sobre KVM.

Variáveis de ambiente:

| Variável | Padrão | Quando trocar |
| --- | --- | --- |
| `KUBEADM_CACHE` | `~/.cache/homelab-kubeadm` | Guardar o OVA em outro disco |
| `K8S_VERSION` | `1.35.12` | Subir outra versão do Kubernetes (`x.y.z`) |
| `CONTAINERD_VERSION` | `2.2.1-0ubuntu1~24.04.4` | O Ubuntu trocou o pacote em `noble-updates` e o pin deixou de existir |
| `OVA_BASE` | `https://cloud-images.ubuntu.com/noble/20261215` | A pasta datada saiu do servidor do Ubuntu |
| `OVA_SHA256` | SHA-256 do OVA dessa pasta | Sempre junto com `OVA_BASE`. Ao trocar o padrão dos dois no `up.sh`, troque também o `image_sha256` do `tests/kubeadm/cluster.sh`, que baixa da mesma pasta |
| `K8S_KEY_FINGERPRINT` | `DE15B14486CD377B9E876E1A234654DA9A296436` | O `pkgs.k8s.io` trocou a chave de assinatura da minor (40 dígitos hexadecimais maiúsculos) |
| `VM_CPUS` | `1` | Repetir o teste com 2 vCPU (ver ADR) |
| `HOSTONLY_ADAPTER` | `VirtualBox Host-Only Ethernet Adapter` | O adaptador tem outro nome (precisa estar em 192.168.56.1) |
| `CP_MEMORY_MIB` | `2560` | Mais ou menos memória no control plane |
| `WORKER_MEMORY_MIB` | 2560, ou 2048 com menos de 6 GiB livres | Forçar um valor |
| `VBOXMANAGE` | achado no `PATH` ou em `C:\Program Files\Oracle\VirtualBox` | Instalação em outro lugar |
| `NETPOL_PROBE_IMAGE` | `busybox:1.37@sha256:...` | Outra imagem de teste (precisa de digest) |

Três coisas envelhecem sozinhas: a pasta datada do OVA (o Ubuntu mantém poucas), o pin do containerd (o Ubuntu substitui o pacote) e a chave do `pkgs.k8s.io`, que expira em 22/02/2029 (conferido em 24/12/2026, depois de ela ser renovada com o mesmo fingerprint). O `up.sh` falha nesses casos, e as variáveis acima trocam os valores. Antes de criar qualquer VM, ele baixa a `Release.key` no host (precisa do `gpg`, que o Git Bash traz) e aborta com a causa se o fingerprint diferir de `K8S_KEY_FINGERPRINT` ou se a chave expirou. Os certificados do cluster valem 1 ano; `kubeadm certs check-expiration` no `kcp` mostra as datas. Para renová-los, recrie o cluster com `down.sh` e `up.sh` ou rode `kubeadm certs renew all` no `kcp`; neste caso reinicie também os static pods do control plane (como root, mova os manifestos de `/etc/kubernetes/manifests` para fora, espere cerca de 30 s e devolva-os) e copie de novo o `/etc/kubernetes/admin.conf` para `cluster/kubeadm/.work/kubeconfig`. Os pins do `up.sh` (Kubernetes, containerd, Calico, local-path, busybox, Traefik) não passam pelo Renovate e mudam à mão. O job `manifests` do CI confere que o `up.sh` e o `ci.yml` fixam a mesma CRD do ServiceMonitor e que o `up.sh` e o `netpol-check.sh` usam o mesmo digest do busybox.
