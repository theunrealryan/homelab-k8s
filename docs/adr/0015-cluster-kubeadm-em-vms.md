# 0015. Cluster kubeadm em VMs do VirtualBox

Status: Aceita

Data: 2026-12-20

> Atualizada depois (21/12/2026): o `up.sh` cria também o Secret `postgres-api`, com a senha do papel `tasks_app` da API, e roda o `scripts/app-role.sh` antes do rollout da API ([ADR 0018](0018-api-com-papel-so-dml.md)).

> Atualizada depois (25/12/2026): o `up.sh` tira do overlay também o CronJob `postgres-backup` e o PVC dele. Ele aplicava os dois sem criar o Secret `postgres-backup` nem o papel `backup`, então o job das 21h não teria como rodar.

## Contexto

Todo o repositório roda no K3s dentro de containers do k3d ([ADR 0003](0003-dev-e-prod-no-mesmo-cluster.md)). O K3s esconde o que um cluster Kubernetes convencional exige: instalar o runtime, o kubelet e o kubeadm em cada nó, fazer o `init` do control plane, escolher o CNI, juntar o worker com `join` e instalar o ingress e a StorageClass. Este ADR registra o teste desse caminho sem migrar o prod, que continua no k3d.

O host é um Windows 11 Home com 8 threads e 32 GiB de RAM. A edição Home não tem o papel Hyper-V, mas o Windows mantém ligado o hypervisor do sistema (a Virtual Machine Platform, que o WSL2 e o Docker Desktop exigem). Por isso o VirtualBox 7.1.8 roda sobre a Windows Hypervisor Platform e não usa VT-x direto. Não há Vagrant, e instalar qualquer coisa que peça UAC está fora do que esta máquina permite.

## Decisão

Dois nós Ubuntu 24.04 em VMs do VirtualBox, criados e destruídos por `cluster/kubeadm/up.sh` e `cluster/kubeadm/down.sh`: `kcp` (control plane, 192.168.56.10) e `kw1` (worker, 192.168.56.11), com 2560 MiB cada (o worker usa 2048 MiB se o host tiver menos de 6 GiB livres na partida) e disco de 20 GiB.

- Imagem: o OVA cloud image do Ubuntu, de uma pasta datada do `cloud-images.ubuntu.com`, com o SHA-256 fixado no script e conferido a cada execução. O disco do OVA é um VMDK streamOptimized que não aceita resize, então o script o clona para VDI, amplia para 20 GiB e troca o disco antes do primeiro boot; o `growpart` do cloud-init expande o sistema de arquivos.
- Provisionamento: cloud-init NoCloud por HTTP. O script serve um diretório com `python -m http.server` em `127.0.0.1:8000`, e cada VM recebe a URL da sua seed (`http://10.0.2.2:8000/<nome>/`) no serial SMBIOS (`DmiSystemSerial`, `ds=nocloud;s=...`). Isso evita criar uma ISO, e o host não tem ferramenta para isso. A NIC NAT precisa de `--nat-localhostreachable1 on` para a VM alcançar o servidor do host.
- Rede: a NIC 1 é NAT, para a saída e para a seed, e as duas VMs têm o mesmo IP NAT (10.0.2.15). A NIC 2 é host-only (virtio, MAC fixo) com o IP fixo do nó, configurado por netplan no user-data. O kubelet usa `--node-ip` com o IP host-only, o `kubeadm init` anuncia `192.168.56.10` e o Calico escolhe a interface pelo CIDR `192.168.56.0/24`. O SSH do host entra por `127.0.0.1:2222` (kcp) e `2223` (kw1).
- Kubernetes 1.35.12 pelo repositório `pkgs.k8s.io`, com a chave conferida pelo fingerprint, `kubeadm`, `kubelet`, `kubectl` e `containerd` fixados por versão e em `apt-mark hold`. O containerd é o do Ubuntu, com `SystemdCgroup = true`.
- CNI: Calico 3.33.1 por manifest, com o pool em `10.244.0.0/16` (o padrão, 192.168.0.0/16, colide com a rede host-only). O Calico entra porque o app depende de NetworkPolicy com `default-deny`, e o kubeadm não traz controlador de NetworkPolicy. As três imagens do manifest são fixadas por digest.
- Storage: `local-path-provisioner` 0.0.39, marcado como StorageClass padrão, porque o PVC do Postgres não declara classe. A imagem e a do helper são fixadas por digest.
- Ingress: Traefik 43.3.1 pelo Helm no `kube-system`, imagem por digest, Service NodePort 30080 para a porta `web`. O chart traz as CRDs `traefik.io` que o overlay usa e os pods levam o label `app.kubernetes.io/name: traefik` que a NetworkPolicy da API exige.
- App: o overlay dev, aplicado como o job `e2e` do CI faz: cópia temporária de `k8s/`, sem o component `tls`, CRD do ServiceMonitor com SHA fixado, Secret `postgres` com senhas aleatórias geradas na hora e imagem do GHCR por digest. O smoke roda do host contra `http://192.168.56.11:30080`, e `netpol-check.sh` testa um caminho negado e um permitido da NetworkPolicy.
- Cada VM usa 1 vCPU, abaixo do mínimo de 2 CPUs que o kubeadm pede para o control plane. Veja Alternativas.
- Depois do provisionamento, o `prep-node.sh` cria `/etc/cloud/cloud-init.disabled`. Sem isso, a cada reinício o cloud-init procura a seed em `10.0.2.2:8000`, não a encontra e cai no DataSourceNone, que gera chaves de host SSH novas.
- Marca: o `up.sh` grava `homelab/kubeadm=1` nos dados extras de cada VM. Ele aborta se já existir uma VM com o mesmo nome, e o `down.sh` ignora VMs sem a marca. O `up.sh` também grava o arquivo `.homelab-kubeadm` na pasta de cada VM, e o `down.sh` só apaga uma pasta de VM, inclusive o resto de uma VM já desregistrada, se esse arquivo existir.
- Tokens de bootstrap: o config do `init` usa `ttl: 10m` e o `up.sh` apaga o token do `init` logo depois, porque ninguém o usa. O join usa um token criado com `kubeadm token create --ttl 10m`, apagado com `kubeadm token delete` depois do join, com sucesso ou falha. Os logs do `init` e do join passam por um filtro que descarta as linhas com a palavra token antes de chegarem ao disco, inclusive quando o `init` falha. O comando de join ainda aparece na linha de comando do worker durante o join.

## O que fica de fora

Terraform e seus add-ons, cert-manager e TLS, policy-controller, Argo CD, monitoring, metrics-server e HPA, e o overlay prod. O cluster kubeadm roda só o overlay dev, sem HTTPS.

## Alternativas

- Vagrant: não está instalado e o instalador exige privilégio de administrador. O `up.sh` faz o que o Vagrantfile faria com `VBoxManage`.
- kind: também usa o kubeadm, mas dentro de containers. Não mostra VMs, a rede entre nós, o `join` nem a escolha do CNI, que são o objetivo.
- Flannel: mais simples, mas não aplica NetworkPolicy. Com ele o `default-deny` do app seria ignorado e o teste de bloqueio passaria a não provar nada.
- WSL2 com systemd: as distros do WSL2 compartilham uma única VM utilitária leve e o mesmo IP virtualizado ([FAQ](https://learn.microsoft.com/en-us/windows/wsl/faq), [wslconfig](https://learn.microsoft.com/en-us/windows/wsl/wsl-config), [rede](https://learn.microsoft.com/en-us/windows/wsl/networking)). Duas distros não dão dois nós com IPs e kernels próprios, então não haveria `join` real entre máquinas distintas.
- 2 vCPU por VM: era o plano inicial. Sobre a WHP o convidado perde interrupções de timer: o boot trava no initramfs, logo antes do benchmark do raid6, e em execução apareceram soft lockups de 28 a 225 s, `rcu: timer wakeup didn't happen` e o `kubeadm init` estourou o timeout. Em testes isolados de boot na mesma VM, 2 de 10 boots com 2 vCPU travaram; com 1 vCPU, 0 de 6 travaram. A amostra é pequena e serve como indício, não como prova. Nos 5 ciclos completos de subida com 1 vCPU nenhum boot travou por timer (um `startvm` falhou por `VBoxHardening` e passou na segunda tentativa), e os logs seriais dos dois nós têm 0 ocorrências de soft lockup, rcu ou timer wakeup. Com 1 vCPU o `kubeadm init` leva cerca de 16 s. O `kubeadm` exige 2 CPUs no control plane, então o config do `init` ignora o preflight `NumCPU` quando `VM_CPUS` é menor que 2. `VM_CPUS` permite repetir o teste com 2.

O cluster com 1 vCPU não serve de referência de desempenho: ocioso, a pressão de CPU (`/proc/pressure/cpu`, linha `some`, avg300) ficou em 30,4 no kcp e 24,5 no kw1, e o etcd registrou 1 aviso `took too long` em 70 linhas de log (142 ms, para um limite de 100 ms).

## Consequências

Medido em 20/12/2026 no host descrito no Contexto, na mesma hora, com o cluster kubeadm ocioso há 9 minutos e o k3d rodando:

| | k3d (stack inteira) | kubeadm em VMs (só dev) |
| --- | --- | --- |
| Memória no host | 4,36 GiB nos 4 containers (`docker stats`). A VM do WSL2, que também guarda page cache, tem 12,0 GiB de WorkingSet | 5,2 GiB nos dois processos de VM (2,6 GiB cada) |
| Disco | cerca de 17,5 GB nos volumes dos 3 nós e 478 MB de imagens | `root.vdi` de 4,8 GB (kcp) e 5,7 GB (kw1), mais 578 MB do OVA em cache |

As versões são K3s v1.35.5 no k3d e kubeadm v1.35.12 nas VMs, e as colunas não têm a mesma carga: o k3d roda monitoring, Argo CD, cert-manager, policy-controller, dev e prod, e o kubeadm roda só o overlay dev com Calico, local-path e Traefik. O kubeadm paga o custo de duas VMs completas, com kernel e sistema operacional, para uma carga bem menor. A tabela não compara CPU, latência das requisições nem estabilidade ao longo do tempo.

Em 5 ciclos completos com 1 vCPU, o `up.sh` levou de 466 a 551 s, com 321 a 372 s até os nós Ready. O VirtualBox sobre a WHP é lento e instável o bastante para o `up.sh` precisar de retry de boot: ele reinicia uma VM cujo serial para de crescer por 45 s, ou que falha ao iniciar, até 6 vezes.

O smoke passou e o teste de NetworkPolicy deu o resultado esperado em todos os ciclos: um pod em `default` não alcança `postgres-0:5432`, e um pod em `tasks-dev` com o label `app.kubernetes.io/name=tasks-api` alcança.

Reinício das VMs, sem rodar o `up.sh`: os nós voltaram Ready 45 s depois do `startvm`, o smoke passou em 102 s e as chaves de host SSH ficaram as mesmas. Num teste anterior, sem o `cloud-init.disabled`, os nós voltaram Ready em 83 s e as chaves foram regeneradas, o que motivou a mudança. O passo a passo está em [Cluster kubeadm em VMs](../kubeadm.md).

Os certificados do cluster valem 1 ano, e a renovação também está em [Cluster kubeadm em VMs](../kubeadm.md). Ela foi testada num cluster recém-criado: depois do `kubeadm certs renew all`, de reiniciar os static pods e de copiar o `admin.conf`, os dois nós voltaram Ready. Os manifestos saem com `sudo sh -c`, porque o glob não casa nada sem um shell root. O kubeconfig antigo continuou aceito até o fim do teste, porque o certificado de cliente antigo vale até expirar.

Exposição: o `--nat-localhostreachable1 on` fica ligado enquanto a VM existir, porque o cloud-init precisa da seed e a flag não é desligada depois. Com ele, processos dentro das VMs alcançam serviços do host em `127.0.0.1`, como a API do k3d (6550) e os redirecionamentos de SSH (2222 e 2223). Isso foi aceito num lab local, onde o código das VMs é o deste repositório e o Ubuntu oficial.

Exceções ao pin por digest que sobram:

- As imagens do control plane (`registry.k8s.io`) são puxadas pelo `kubeadm` por versão (v1.35.12), sem digest.
- Os pacotes `kubelet`, `kubeadm`, `kubectl` e `containerd` são fixados por versão do apt, não por hash. O pin do containerd quebra quando o Ubuntu substitui o pacote em `noble-updates`.
- O chart do Traefik é fixado por versão, não por digest.
- O OVA vem de uma pasta datada com SHA-256 fixado. O Ubuntu mantém poucas (havia 6 em 20/12), então a fixada some mais cedo ou mais tarde.
- A chave de `pkgs.k8s.io` é conferida pelo fingerprint `DE15 B144 86CD 377B 9E87 6E1A 2346 54DA 9A29 6436`, que está no [issue kubernetes/release#4552](https://github.com/kubernetes/release/issues/4552). Antes de importar qualquer VM, o `up.sh` confere o fingerprint e a validade, e aborta se um dos dois falhar.
- Os pins do `up.sh` não têm comentário `# renovate:` e o `renovate.json` não lê `cluster/kubeadm/`. São o retrato de 20/12/2026 e mudam à mão. O pin do prometheus-operator tem um segundo dono, o `ci.yml`, que o Renovate atualiza; o job `manifests` falha se o `up.sh` e o `ci.yml` divergirem, e a nota do PR do Renovate lembra de mudar o `up.sh`. O mesmo job confere que o digest do busybox do `up.sh` é o do `netpol-check.sh`.

As variáveis que trocam esses valores estão em [Cluster kubeadm em VMs](../kubeadm.md).

### Medição de 21/12/2026 com o papel `tasks_app`

Um ciclo completo (`up.sh`, validações e `down.sh`) rodou em 21/12/2026 no mesmo host, com o `up.sh` que já criava o Secret `postgres-api` e chamava o `scripts/app-role.sh`. O `up.sh` terminou com saída 0 em 627 s, com os nós Ready em 375 s e o smoke OK em 615 s. O total ficou 76 s acima do maior dos 5 ciclos anteriores (551 s), e a etapa do overlay dev passou de 66 para 142 s. A RAM livre do host foi de 7,97 GiB antes do `up.sh` para 5,63 GiB com as duas VMs ligadas e 4,18 GiB ao fim do ciclo, com o k3d rodando. O `app-role.sh` terminou na primeira chamada.

Validações no fim do `up.sh`:

- Os 15 pods de todos os namespaces estavam `1/1 Running` com 0 reinícios.
- O `smoke.sh` e o `netpol-check.sh` deram o resultado esperado.
- O `pg_stat_activity` do banco `tasks` mostrou 2 conexões de `tasks_app` e nenhuma de `tasks`.
- Com `SET ROLE tasks_app`, `CREATE TABLE x()` falhou com `permission denied for schema public` e `DROP TABLE tasks` com `must be owner of table tasks`. Numa transação desfeita, `INSERT`, `UPDATE` e `DELETE` em `tasks` retornaram `INSERT 0 1`, `UPDATE 1` e `DELETE 1`.
- `has_table_privilege` para `tasks_app`: `DELETE` em `tasks` `t`, `TRUNCATE` em `tasks` `f`, `INSERT` em `schema_migrations` `f`. O papel não é superuser. O container `api` do Deployment tem `PGUSER=tasks_app`.

O `down.sh` removeu as duas VMs, mas as pastas delas sobraram com um log em uso pelo VBoxSVC (`Device or resource busy`) e foram apagadas à mão.

## Gatilho de revisão

Revisar quando o VirtualBox passar de 7.1.8 ou quando o host deixar de usar a WHP, para repetir o teste de 2 vCPU. Se o kubeadm for ser o destino do prod, o próximo passo é aplicar o Terraform dos add-ons nele, o que esta ADR não cobre.

Reversão: `bash cluster/kubeadm/down.sh` desliga e remove as duas VMs que o `up.sh` criou, para o servidor de seed e apaga do `cluster/kubeadm/.work` o que o `up.sh` gerou, menos a chave SSH. O OVA em cache (`$KUBEADM_CACHE`, por padrão `~/.cache/homelab-kubeadm`) e a chave SSH em `cluster/kubeadm/.work` ficam no disco até serem apagados à mão. Nada fora disso e da pasta de VMs do VirtualBox muda, e o k3d segue como cluster do repositório.
