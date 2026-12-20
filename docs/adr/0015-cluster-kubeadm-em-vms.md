# 0015. Cluster kubeadm em VMs do VirtualBox

Status: Aceita

Data: 2026-12-20

## Contexto

Todo o repositório roda no K3s dentro de containers do k3d ([ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md)). O K3s esconde o que um cluster Kubernetes convencional exige: instalar o runtime, o kubelet e o kubeadm em cada nó, fazer o `init` do control plane, escolher o CNI, juntar o worker com `join` e instalar o ingress e a StorageClass. O item D12 do plano pede provar esse caminho sem migrar o prod, que continua no k3d.

O host é um Windows 11 Home com 8 threads e 32 GiB de RAM. O VirtualBox 7.1.8 roda sobre a Windows Hypervisor Platform porque o Docker Desktop usa o WSL2 e mantém o Hyper-V ligado, então o VirtualBox não usa VT-x direto. Não há Vagrant, e instalar qualquer coisa que peça UAC está fora do que esta máquina permite.

## Decisão

Dois nós Ubuntu 24.04 em VMs do VirtualBox, criados e destruídos por `cluster/kubeadm/up.sh` e `cluster/kubeadm/down.sh`: `kcp` (control plane, 192.168.56.10) e `kw1` (worker, 192.168.56.11), com 2560 MiB cada (o worker usa 2048 MiB se o host tiver menos de 6 GiB livres na partida) e disco de 20 GiB.

- Imagem: o OVA cloud image do Ubuntu, de uma pasta datada do `cloud-images.ubuntu.com`, com o SHA-256 fixado no script e conferido a cada execução. O disco do OVA é um VMDK streamOptimized que não aceita resize, então o script o clona para VDI, amplia para 20 GiB e troca o disco antes do primeiro boot; o `growpart` do cloud-init expande o sistema de arquivos.
- Provisionamento: cloud-init NoCloud por HTTP. O script serve um diretório com `python -m http.server` em `127.0.0.1:8000`, e cada VM recebe a URL da sua seed (`http://10.0.2.2:8000/<nome>/`) no serial SMBIOS (`DmiSystemSerial`, `ds=nocloud;s=...`). Isso evita criar uma ISO, e o host não tem ferramenta para isso. A NIC NAT precisa de `--nat-localhostreachable1 on` para a VM alcançar o servidor do host.
- Rede: a NIC 1 é NAT, para a saída e para a seed, e as duas VMs têm o mesmo IP NAT (10.0.2.15). A NIC 2 é host-only (virtio, MAC fixo) com o IP fixo do nó, configurado por netplan no user-data. O kubelet usa `--node-ip` com o IP host-only, o `kubeadm init` anuncia `192.168.56.10` e o Calico escolhe a interface pelo CIDR `192.168.56.0/24`. O SSH do host entra por `127.0.0.1:2222` (kcp) e `2223` (kw1).
- Kubernetes 1.35.12 pelo repositório `pkgs.k8s.io`, com a chave conferida pelo fingerprint, `kubeadm`, `kubelet`, `kubectl` e `containerd` fixados por versão e em `apt-mark hold`. O containerd é o do Ubuntu, com `SystemdCgroup = true`.
- CNI: Calico 3.33.1 por manifest, com o pool em `10.244.0.0/16` (o padrão, 192.168.0.0/16, colide com a rede host-only). O Calico entra porque o app depende de NetworkPolicy com `default-deny`, e o kubeadm não traz controlador de NetworkPolicy. As três imagens do manifest são fixadas por digest.
- Storage: `local-path-provisioner` 0.0.39, marcado como StorageClass padrão, porque o PVC do Postgres não declara classe. A imagem e a do helper são fixadas por digest.
- Ingress: Traefik 43.3.1 pelo Helm no `kube-system`, imagem por digest, Service NodePort 30080 para a porta `web`. O chart traz as CRDs `traefik.io` que o overlay usa e os pods levam o label `app.kubernetes.io/name: traefik` que a NetworkPolicy da API exige.
- App: o overlay dev, aplicado como o job `e2e` do CI faz: cópia temporária de `k8s/`, sem o component `tls`, CRD do ServiceMonitor com SHA fixado, Secret `postgres` com senhas aleatórias geradas na hora e imagem do GHCR por digest. O smoke roda do host contra `http://192.168.56.11:30080`, e `netpol-check.sh` prova a NetworkPolicy.
- Cada VM usa 1 vCPU. Veja Alternativas.

## O que fica de fora

Terraform e seus add-ons, cert-manager e TLS, policy-controller, Argo CD, monitoring, metrics-server e HPA, e o overlay prod. O cluster kubeadm roda só o overlay dev, sem HTTPS.

## Alternativas

- Vagrant: não está instalado e o instalador exige privilégio de administrador. O `up.sh` faz o que o Vagrantfile faria com `VBoxManage`.
- kind: também usa o kubeadm, mas dentro de containers. Não mostra VMs, a rede entre nós, o `join` nem a escolha do CNI, que são o objetivo.
- Flannel: mais simples, mas não aplica NetworkPolicy. Com ele o `default-deny` do app seria ignorado e o teste de bloqueio passaria a não provar nada.
- 2 vCPU por VM: era o plano inicial. Sobre a WHP o convidado perde interrupções de timer: o boot trava no initramfs, logo antes do benchmark do raid6, e em execução apareceram soft lockups de minutos, `rcu: timer wakeup didn't happen` e o `kubeadm init` estourou o timeout. Num teste repetido na mesma VM, 2 de 10 boots com 2 vCPU travaram; com 1 vCPU, 6 de 6 passaram. Nos ciclos de subida, em que a segunda VM inicia enquanto a primeira roda `apt`, o travamento foi mais frequente. Com 1 vCPU o `kubeadm init` leva cerca de 16 s e o cluster ficou estável nos ciclos medidos. O `kubeadm` exige 2 CPUs no control plane, então o config do `init` ignora o preflight `NumCPU` quando `VM_CPUS` é menor que 2. `VM_CPUS` permite repetir o teste com 2.

## Consequências

Medido em 20/12/2026 no host descrito no Contexto, com o k3d do repositório rodando ao mesmo tempo. Os números do kubeadm são do último ciclo (`down.sh` e `up.sh` com o OVA baixado de novo), com o worker em 2560 MiB. Os do k3d são do `docker stats` lido no mesmo dia, sem alterar nada, mais os tempos da primeira execução do `bootstrap` no CI, que roda num runner e não neste host.

| | k3d (stack inteira) | kubeadm em VMs (só dev) |
| --- | --- | --- |
| Memória no host | 4,4 GiB nos containers (server-0 2,56 GiB, agents 854 MiB e 954 MiB, load balancer 27 MiB) | 5,2 GiB nos dois processos de VM (2.660 MiB cada, `WorkingSet64` do VBoxHeadless) |
| Memória usada dentro dos nós | 2.125 MiB de pods, medidos em 14/12 | `free -m`: kcp 1.096 MiB de 2.469, kw1 693 MiB de 2.469 |
| Tempo de subida | cluster em 31 s; `bootstrap.sh` inteiro em 232 s, com Terraform e prod | nós Ready em 364 s, smoke OK em 511 s, `up.sh` completo em 523 s |
| Disco | imagens de 337 MB (k3s), 106 MB (proxy) e 35 MB (tools); camada gravável dos containers abaixo de 1 MB | `root.vdi` de 4,8 GB (kcp) e 5,7 GB (kw1), mais 578 MB do OVA em cache |

O k3d roda a stack inteira (monitoring, Argo CD, cert-manager, policy-controller, dev e prod) e o kubeadm roda só o overlay dev com Calico, local-path e Traefik, então a comparação de memória não é entre cargas iguais: o kubeadm paga o custo de duas VMs completas, com kernel e sistema operacional, para uma carga bem menor. O worker com 2048 MiB (quando o host tinha menos de 6 GiB livres) somou 4,8 GiB nos processos de VM.

Tempo por etapa do último ciclo, em segundos acumulados desde o início do `up.sh`:

| Etapa | Acumulado |
| --- | --- |
| OVA baixado (578 MB) e conferido | 53 |
| Import, clone para VDI e resize das duas VMs | 82 |
| kcp responde SSH | 132 |
| kw1 responde SSH | 183 |
| Nós preparados (containerd, pacotes, imagens do control plane) | 277 |
| `kubeadm init` | 294 |
| Calico aplicado e worker junto | 303 |
| Nós Ready | 364 |
| local-path | 411 |
| Traefik | 437 |
| Overlay dev rodando | 510 |
| Smoke OK | 511 |
| Teste de NetworkPolicy | 523 |

Sem o download do OVA (o arquivo já em cache), os dois ciclos anteriores ficaram em 360 e 372 s até os nós Ready, 520 e 535 s até o smoke, e 537 e 551 s no total. O VirtualBox sobre a WHP é lento e instável o bastante para o `up.sh` precisar de retry de boot: ele reinicia uma VM cujo serial para de crescer por 45 s, ou que falha ao iniciar, até 6 vezes. No último ciclo nenhuma VM precisou de retry; no ciclo anterior o `startvm` do kw1 falhou uma vez (`VBoxHardening`, erro `0xc0000004`) e passou na segunda.

O smoke passou e o teste de NetworkPolicy deu o resultado esperado em todos os ciclos: um pod em `default` não alcança `postgres-0:5432`, e um pod em `tasks-dev` com o label `app.kubernetes.io/name=tasks-api` alcança. O alvo é o IP do pod, porque o Service `postgres` é headless e não tem ClusterIP.

Exceções ao pin por digest que sobram:

- As imagens do control plane (`registry.k8s.io`) são puxadas pelo `kubeadm` por versão (v1.35.12), sem digest.
- Os pacotes `kubelet`, `kubeadm`, `kubectl` e `containerd` são fixados por versão do apt, não por hash. O pin do containerd (`2.2.1-0ubuntu1~24.04.4`) quebra quando o Ubuntu substitui o pacote em `noble-updates`; `CONTAINERD_VERSION` troca o valor.
- O chart do Traefik é fixado por versão, não por digest.
- O OVA vem de uma pasta datada (`noble/20261215`) com SHA-256 fixado. O Ubuntu mantém poucas pastas datadas (havia 6 em 20/12), então a fixada some mais cedo ou mais tarde; `OVA_BASE` e `OVA_SHA256` apontam para outra.
- A chave de `pkgs.k8s.io` é conferida pelo fingerprint `DE15 B144 86CD 377B 9E87 6E1A 2346 54DA 9A29 6436`, que está no [issue kubernetes/release#4552](https://github.com/kubernetes/release/issues/4552). Essa chave expira em 29/12/2026. Se for renovada com o mesmo fingerprint, o script continua funcionando; se trocar de chave, o preparo dos nós falha na conferência até o fingerprint do script ser atualizado.

## Gatilho de revisão

Revisar quando o VirtualBox passar de 7.1.8 ou quando o host deixar de usar a WHP, para repetir o teste de 2 vCPU. Se o kubeadm for ser o destino do prod, o próximo passo é aplicar o Terraform dos add-ons nele, o que esta ADR não cobre.

Reversão: `bash cluster/kubeadm/down.sh` desliga e remove as duas VMs, para o servidor de seed e apaga o kubeconfig e os logs com token. Nada fora de `cluster/kubeadm/` e da pasta de VMs do VirtualBox muda, e o k3d segue como cluster do repositório.
