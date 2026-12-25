#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

case "$(uname -s)" in
  MINGW* | MSYS*) ;;
  *)
    echo "este script roda no Git Bash do Windows com VirtualBox; sistema atual: $(uname -s)" >&2
    exit 1
    ;;
esac

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work="$here/.work"
cache="${KUBEADM_CACHE:-$HOME/.cache/homelab-kubeadm}"

k8s_version="${K8S_VERSION:-1.35.12}"
[[ "$k8s_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "K8S_VERSION inválida: $k8s_version" >&2; exit 1; }
k8s_minor="${k8s_version%.*}"
k8s_key_fingerprint="${K8S_KEY_FINGERPRINT:-DE15B14486CD377B9E876E1A234654DA9A296436}"
[[ "$k8s_key_fingerprint" =~ ^[0-9A-F]{40}$ ]] || { echo "K8S_KEY_FINGERPRINT inválido: use 40 dígitos hexadecimais maiúsculos, sem espaços" >&2; exit 1; }
k8s_key_url="https://pkgs.k8s.io/core:/stable:/v${k8s_minor}/deb/Release.key"
containerd_version="${CONTAINERD_VERSION:-2.2.1-0ubuntu1~24.04.4}"
pod_cidr=10.244.0.0/16
hostonly_cidr=192.168.56.0/24
seed_port=8000

ova_name=noble-server-cloudimg-amd64.ova
ova_base="${OVA_BASE:-https://cloud-images.ubuntu.com/noble/20261215}"
ova_sha256="${OVA_SHA256:-e2e1e8fbd643499f3825a75a7626071cfe935c94ee2c695ca9949ec28a71cf12}"

calico_version=v3.33.1
calico_sha256=3368e62807b949438842e31f46c9b6df741731b4c755d0a622dd062b2cb20495
calico_images=(
  "quay.io/calico/calico:v3.33.1@sha256:fc7c26a079896ada2bea3b0bd7732430e0b095a9af726ed2150fe0894d748d4b"
  "quay.io/calico/node:v3.33.1@sha256:1820b229f4aa6192bd2fc73930fcebd724387e6b8ff944c45061e81529bbd337"
  "quay.io/calico/third-party-cni-plugins:v3.33.1@sha256:3e1f07559df83c36cc3ff6db7d288e8893893ea9517434d5d9cf1e326737b6f3"
)
local_path_version=v0.0.39
local_path_sha256=6e588dc255fea9799e13e5d34336fbd84fe1d9a9700acf61c6dd6138cc754103
local_path_image=docker.io/rancher/local-path-provisioner:v0.0.39@sha256:1032cd465cdc5be1a30ac0516d19faa853effcb8affba6b5a3d9c71779dc54a7
local_path_helper_image=docker.io/library/busybox:1.37@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
traefik_chart_version=43.3.1
traefik_version=v3.8.2
traefik_digest=sha256:941d9c397e4e3a22376d0c7d188c441375f42ff6314330a67ab9ea5a21c32968
prometheus_operator_version=v0.95.2
servicemonitor_crd_sha256=373fabaf6f5b68c5a155fa94486d4e8a2863c4aa6478b066a62d0767cd86ab1f

vm_cpus="${VM_CPUS:-1}"
[[ "$vm_cpus" =~ ^[1-9][0-9]*$ ]] || { echo "VM_CPUS inválido: $vm_cpus" >&2; exit 1; }
hostonly_adapter="${HOSTONLY_ADAPTER:-VirtualBox Host-Only Ethernet Adapter}"
hostonly_gateway=192.168.56.1
cp_name=kcp
cp_ip=192.168.56.10
cp_port=2222
cp_mem="${CP_MEMORY_MIB:-2560}"
w_name=kw1
w_ip=192.168.56.11
w_port=2223
w_mem="${WORKER_MEMORY_MIB:-}"

start=$(date +%s)
step() { echo "[$(( $(date +%s) - start ))s] $*"; }
die() { echo "$*" >&2; exit 1; }

wp() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

vbm_bin="${VBOXMANAGE:-}"
if [ -z "$vbm_bin" ]; then
  if command -v VBoxManage >/dev/null 2>&1; then
    vbm_bin=$(command -v VBoxManage)
  elif [ -x "/c/Program Files/Oracle/VirtualBox/VBoxManage.exe" ]; then
    vbm_bin="/c/Program Files/Oracle/VirtualBox/VBoxManage.exe"
  else
    die "VBoxManage não encontrado; defina VBOXMANAGE"
  fi
fi
vbm() { "$vbm_bin" "$@" | tr -d '\r'; }

vm_exists() {
  local vms
  vms=$(vbm list vms)
  grep -q "^\"$1\" " <<<"$vms"
}
vm_marked() {
  local out
  out=$(vbm getextradata "$1" homelab/kubeadm)
  grep -q '^Value: 1$' <<<"$out"
}
port_busy() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

free_mib() {
  local kb
  kb=$(powershell.exe -NoProfile -Command '(Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory' 2>/dev/null | tr -d '\r') || true
  if [[ "$kb" =~ ^[0-9]+$ ]]; then echo $((kb / 1024)); else echo 0; fi
}

python_bin=""
for candidate in python python3; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c '' >/dev/null 2>&1; then
    python_bin=$candidate
    break
  fi
done
[ -n "$python_bin" ] || die "python não encontrado"
for tool in ssh ssh-keygen curl openssl gpg kubectl helm sha256sum awk sed tr stat grep cygpath; do
  command -v "$tool" >/dev/null 2>&1 || die "ferramenta ausente: $tool"
done

check_k8s_key() {
  local keyfile info pubs fpr expires now
  keyfile=$(mktemp)
  if ! curl -fsSL --retry 3 -o "$(wp "$keyfile")" "$k8s_key_url"; then
    rm -f "$keyfile"
    die "não consegui baixar a chave do pkgs.k8s.io: $k8s_key_url"
  fi
  info=$(gpg --show-keys --with-colons "$(wp "$keyfile")" 2>/dev/null) || info=""
  rm -f "$keyfile"
  pubs=$(grep -c '^pub:' <<<"$info") || true
  [ "$pubs" -eq 1 ] || die "a chave de $k8s_key_url deveria ter 1 chave pública e tem $pubs"
  fpr=$(awk -F: '/^fpr:/ {print $10; exit}' <<<"$info")
  [ "$fpr" = "$k8s_key_fingerprint" ] || die "o fingerprint da chave do pkgs.k8s.io v$k8s_minor é $fpr e o esperado é $k8s_key_fingerprint; confira a troca de chave e ajuste K8S_KEY_FINGERPRINT"
  expires=$(awk -F: '/^pub:/ {print $7; exit}' <<<"$info")
  if [ -n "$expires" ]; then
    now=$(date +%s)
    [ "$expires" -gt $((now + 3600)) ] || die "a chave do pkgs.k8s.io v$k8s_minor expirou ou expira em menos de 1 h ($(date -u -d "@$expires" '+%Y-%m-%d %H:%M UTC')); o apt dos nós recusaria o repositório"
    if [ "$expires" -lt $((now + 2592000)) ]; then
      echo "aviso: a chave do pkgs.k8s.io v$k8s_minor expira em $(date -u -d "@$expires" '+%Y-%m-%d %H:%M UTC')" >&2
    fi
  fi
}
check_k8s_key

for vm in "$cp_name" "$w_name"; do
  if vm_exists "$vm"; then
    if vm_marked "$vm"; then die "a VM $vm já existe; rode cluster/kubeadm/down.sh antes"; fi
    die "já existe uma VM chamada $vm que não foi criada por este script; renomeie ou remova essa VM"
  fi
done
for port in "$cp_port" "$w_port" "$seed_port"; do
  if port_busy "$port"; then die "a porta 127.0.0.1:$port está em uso; rode cluster/kubeadm/down.sh ou libere a porta"; fi
done
hostonlyifs=$(vbm list hostonlyifs)
adapter_ip=$(awk -v n="$hostonly_adapter" '$1=="Name:" {sub(/^Name: */, ""); cur=$0} $1=="IPAddress:" && cur==n {print $2; exit}' <<<"$hostonlyifs")
[ "$adapter_ip" = "$hostonly_gateway" ] || die "o adaptador host-only '$hostonly_adapter' precisa existir com o IP $hostonly_gateway (atual: ${adapter_ip:-ausente})"

if [ -z "$w_mem" ]; then
  free=$(free_mib)
  if [ "$free" -eq 0 ]; then
    w_mem=2048
    echo "aviso: não consegui ler a RAM livre do host; worker com ${w_mem} MiB" >&2
  elif [ "$free" -lt 6144 ]; then
    w_mem=2048
  else
    w_mem=2560
  fi
  step "RAM livre no host: ${free} MiB; worker com ${w_mem} MiB"
fi

step "imagem base"
mkdir -p "$cache" "$work"
ova="$cache/$ova_name"
if [ ! -f "$ova" ]; then
  curl -fSL --retry 3 -o "$(wp "$ova.part")" "$ova_base/$ova_name"
  echo "$ova_sha256  $ova.part" | sha256sum -c - || { rm -f "$ova.part"; die "sha256 do OVA baixado não confere com o fixado"; }
  mv "$ova.part" "$ova"
else
  echo "$ova_sha256  $ova" | sha256sum -c - || die "sha256 do OVA em cache não confere com o fixado; apague $ova"
fi

step "chave ssh e seeds"
if [ ! -f "$work/id_ed25519" ]; then
  ssh-keygen -q -t ed25519 -N "" -f "$work/id_ed25519"
fi
ssh_key=$(cut -d' ' -f1,2 "$work/id_ed25519.pub")
run_id=$(date +%s)
rm -rf "$work/seed"
mkdir -p "$work/seed"
sed "s/^/      /" "$here/cloud-init/prep-node.sh" >"$work/prep-node.indented"

mac_colon() { echo "$1" | sed 's/../&:/g; s/:$//'; }

render_seed() {
  local name=$1 ip=$2 role=$3 mac_ho=$4 f
  mkdir -p "$work/seed/$name"
  for f in meta-data user-data; do
    sed \
      -e "s|@HOSTNAME@|$name|g" \
      -e "s|@RUN_ID@|$run_id|g" \
      -e "s|@SSH_KEY@|$ssh_key|g" \
      -e "s|@NODE_IP@|$ip|g" \
      -e "s|@ROLE@|$role|g" \
      -e "s|@K8S_VERSION@|$k8s_version|g" \
      -e "s|@K8S_MINOR@|$k8s_minor|g" \
      -e "s|@K8S_KEY_FINGERPRINT@|$k8s_key_fingerprint|g" \
      -e "s|@CONTAINERD_VERSION@|$containerd_version|g" \
      -e "s|@MAC_HOSTONLY@|$(mac_colon "$mac_ho")|g" \
      -e "/@PREP_NODE@/{r $work/prep-node.indented
d}" \
      "$here/cloud-init/$f.tpl" >"$work/seed/$name/$f"
  done
}

mac_cp_nat=080027A0A010
mac_cp_ho=080027A0B010
mac_w_nat=080027A0A011
mac_w_ho=080027A0B011
render_seed "$cp_name" "$cp_ip" control-plane "$mac_cp_ho"
render_seed "$w_name" "$w_ip" worker "$mac_w_ho"

seed_pid=""
stop_seed() {
  if [ -n "$seed_pid" ]; then kill "$seed_pid" 2>/dev/null || true; fi
  rm -f "$work/seed.pid"
}
trap stop_seed EXIT
"$python_bin" -m http.server "$seed_port" --bind 127.0.0.1 --directory "$(wp "$work/seed")" >"$work/seed.log" 2>&1 &
seed_pid=$!
echo "$seed_pid" >"$work/seed.pid"
for name in "$cp_name" "$w_name"; do
  for attempt in $(seq 1 15); do
    if curl -fsS "http://127.0.0.1:$seed_port/$name/meta-data" >/dev/null 2>&1; then break; fi
    if [ "$attempt" -eq 15 ]; then die "servidor de seed não respondeu para $name"; fi
    sleep 1
  done
done

create_vm() {
  local name=$1 mem=$2 ssh_port=$3 mac_nat=$4 mac_ho=$5 dir disk
  vbm import "$(wp "$ova")" --vsys 0 --vmname "$name" --cpus "$vm_cpus" --memory "$mem" >/dev/null
  vbm setextradata "$name" homelab/kubeadm 1
  dir=$(vbm showvminfo "$name" --machinereadable | sed -n 's/^CfgFile="\(.*\)"$/\1/p' | sed 's/\\\\/\\/g; s/\\[^\\]*$//')
  [ -n "$dir" ] || die "não achei a pasta da VM $name"
  printf '1\n' >"$(cygpath -u "$dir")/.homelab-kubeadm" || die "não consegui gravar a marca na pasta da VM $name"
  disk=$(vbm showvminfo "$name" --machinereadable | sed -n 's/^"SCSI-0-0"="\(.*\)"$/\1/p' | sed 's/\\\\/\\/g')
  vbm clonemedium disk "$disk" "$dir\\root.vdi" --format VDI >/dev/null
  vbm modifymedium disk "$dir\\root.vdi" --resize 20480 >/dev/null
  vbm storageattach "$name" --storagectl SCSI --port 0 --device 0 --type hdd --medium "$dir\\root.vdi" >/dev/null
  vbm storagectl "$name" --name Floppy --remove
  vbm closemedium disk "$disk" --delete >/dev/null
  vbm modifyvm "$name" \
    --vm-process-priority high \
    --nic1 nat --macaddress1 "$mac_nat" --nat-localhostreachable1 on \
    --natpf1 "ssh,tcp,127.0.0.1,$ssh_port,,22" \
    --nic2 hostonly --hostonlyadapter2 "$hostonly_adapter" --macaddress2 "$mac_ho" --nic-type2 virtio \
    --uart1 0x3F8 4 --uartmode1 file "$(wp "$work/serial-$name.log")"
  vbm setextradata "$name" "VBoxInternal/Devices/pcbios/0/Config/DmiSystemSerial" "ds=nocloud;s=http://10.0.2.2:$seed_port/$name/"
}

step "VMs"
create_vm "$cp_name" "$cp_mem" "$cp_port" "$mac_cp_nat" "$mac_cp_ho"
create_vm "$w_name" "$w_mem" "$w_port" "$mac_w_nat" "$mac_w_ho"
ssh_opts=(-i "$work/id_ed25519" -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=\"$work/known_hosts\"" -o LogLevel=ERROR -o ConnectTimeout=20 -o BatchMode=yes)
node_ssh() { local port=$1; shift; ssh "${ssh_opts[@]}" -p "$port" ubuntu@127.0.0.1 "$@"; }

serial_size() { stat -c %s "$work/serial-$1.log" 2>/dev/null || echo 0; }

boot_vm() {
  local name=$1 port=$2 attempt began last_change now size last_size
  for attempt in 1 2 3 4 5 6; do
    ssh-keygen -q -R "[127.0.0.1]:$port" -f "$work/known_hosts" >/dev/null 2>&1 || true
    if ! vbm startvm "$name" --type headless >/dev/null; then
      step "$name não iniciou (tentativa $attempt); repetindo"
      sleep 5
      continue
    fi
    began=$(date +%s)
    last_change=$began
    last_size=-1
    while :; do
      if node_ssh "$port" true 2>/dev/null; then
        step "$name responde ssh (tentativa $attempt)"
        return 0
      fi
      now=$(date +%s)
      size=$(serial_size "$name")
      if [ "$size" -ne "$last_size" ]; then
        last_size=$size
        last_change=$now
      fi
      if [ $((now - last_change)) -ge 45 ] || [ $((now - began)) -ge 300 ]; then break; fi
      sleep 3
    done
    step "$name travou no boot (tentativa $attempt); reiniciando"
    vbm controlvm "$name" poweroff || true
    sleep 3
  done
  die "$name não respondeu ssh após 6 tentativas; veja $work/serial-$name.log"
}

wait_prep() {
  local name=$1 port=$2 state _
  for _ in $(seq 1 180); do
    state=$(node_ssh "$port" 'if [ -f /var/lib/prep-node.done ]; then echo DONE; elif sudo cloud-init status 2>/dev/null | grep -qE "status: (error|degraded)"; then echo ERROR; else echo WAIT; fi' 2>/dev/null) || state=NOSSH
    case "$state" in
      DONE)
        step "$name preparado"
        return 0
        ;;
      ERROR)
        node_ssh "$port" "sudo tail -30 /var/log/cloud-init-output.log" >&2 || true
        die "cloud-init falhou em $name; veja $work/serial-$name.log"
        ;;
    esac
    sleep 10
  done
  die "preparo do nó $name não terminou em 30 min"
}

step "boot e preparo dos nós"
boot_vm "$cp_name" "$cp_port"
boot_vm "$w_name" "$w_port"
wait_prep "$cp_name" "$cp_port"
wait_prep "$w_name" "$w_port"
stop_seed
seed_pid=""

kubeconfig="$work/kubeconfig"
kc() { kubectl --kubeconfig "$(wp "$kubeconfig")" "$@"; }
retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if "$@"; then return 0; fi
    echo "tentativa $attempt/5 falhou: $*" >&2
    sleep 10
  done
  die "falhou após 5 tentativas: $*"
}

step "kubeadm init"
if [ "$vm_cpus" -lt 2 ]; then
  preflight_expr='s|^@PREFLIGHT@$|  ignorePreflightErrors: [NumCPU]|'
else
  preflight_expr='/^@PREFLIGHT@$/d'
fi
sed -e "s|@NODE_IP@|$cp_ip|g" -e "s|@HOSTNAME@|$cp_name|g" -e "s|@K8S_VERSION@|$k8s_version|g" -e "s|@POD_CIDR@|$pod_cidr|g" -e "$preflight_expr" \
  "$here/kubeadm-config.tpl" | node_ssh "$cp_port" "cat >/tmp/kubeadm-config.yaml"
token_lines='token'
if ! node_ssh "$cp_port" "sudo kubeadm init --config /tmp/kubeadm-config.yaml" 2>&1 | sed -E "/$token_lines/Id" >"$work/kubeadm-init.log"; then
  tail -40 "$work/kubeadm-init.log" >&2
  die "kubeadm init falhou; log em $work/kubeadm-init.log"
fi
node_ssh "$cp_port" "sudo kubeadm token list | awk 'NR>1 {print \$1}' | xargs -r -n1 sudo kubeadm token delete" >/dev/null || die "não consegui apagar o token do init"
(umask 077; node_ssh "$cp_port" "sudo cat /etc/kubernetes/admin.conf" >"$kubeconfig")

step "calico $calico_version"
calico="$work/calico.yaml"
curl -fsSL --retry 3 -o "$(wp "$calico")" "https://raw.githubusercontent.com/projectcalico/calico/$calico_version/manifests/calico.yaml"
echo "$calico_sha256  $calico" | sha256sum -c -
for image in "${calico_images[@]}"; do
  sed -i "s|image: ${image%%@*}\$|image: $image|" "$calico"
done
test "$(grep -c 'image: .*@sha256:' "$calico")" -eq 6 || die "nem todas as imagens do Calico foram fixadas por digest"
sed -i \
  -e "s|^\( *\)# - name: CALICO_IPV4POOL_CIDR|\1- name: CALICO_IPV4POOL_CIDR|" \
  -e "s|^\( *\)#   value: \"192.168.0.0/16\"|\1  value: \"$pod_cidr\"|" \
  -e "/^ *- name: IP\$/{n;s|\$|\n            - name: IP_AUTODETECTION_METHOD\n              value: \"cidr=$hostonly_cidr\"|}" \
  "$calico"
grep -q "value: \"$pod_cidr\"" "$calico" || die "ajuste do CIDR do Calico não aplicou"
grep -q "cidr=$hostonly_cidr" "$calico" || die "ajuste da autodetecção do Calico não aplicou"
retry kc apply -f "$(wp "$calico")" >/dev/null

step "join do worker"
join=$(node_ssh "$cp_port" "sudo kubeadm token create --ttl 10m --print-join-command")
join_token=$(sed -n 's/.*--token \([^ ]*\).*/\1/p' <<<"$join")
[[ "$join_token" =~ ^[a-z0-9]{6}\.[a-z0-9]{16}$ ]] || die "não reconheci o token no comando de join"
join_ok=1
node_ssh "$w_port" "sudo $join" 2>&1 | sed -E "/$token_lines/Id" >"$work/kubeadm-join.log" || join_ok=0
node_ssh "$cp_port" "sudo kubeadm token delete $join_token" >/dev/null || echo "aviso: não consegui apagar o token do join; ele expira em 10 min" >&2
if [ "$join_ok" -eq 0 ]; then
  tail -40 "$work/kubeadm-join.log" >&2
  die "kubeadm join falhou; log em $work/kubeadm-join.log"
fi
kc wait --for=condition=Ready node --all --timeout=600s
kc get nodes -o wide
ready_at=$(( $(date +%s) - start ))
step "nós Ready"

step "local-path-provisioner $local_path_version"
lpp="$work/local-path-storage.yaml"
curl -fsSL --retry 3 -o "$(wp "$lpp")" "https://raw.githubusercontent.com/rancher/local-path-provisioner/$local_path_version/deploy/local-path-storage.yaml"
echo "$local_path_sha256  $lpp" | sha256sum -c -
sed -i \
  -e "s|image: docker.io/rancher/local-path-provisioner:v0.0.39\$|image: $local_path_image|" \
  -e "s|image: docker.io/library/busybox\$|image: $local_path_helper_image|" \
  "$lpp"
test "$(grep -c 'image: .*@sha256:' "$lpp")" -eq 2 || die "nem todas as imagens do local-path foram fixadas por digest"
retry kc apply -f "$(wp "$lpp")" >/dev/null
retry kc patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
kc -n local-path-storage rollout status deployment/local-path-provisioner --timeout=300s

step "traefik chart $traefik_chart_version"
retry helm upgrade --install traefik traefik --repo https://traefik.github.io/charts --version "$traefik_chart_version" \
  --kubeconfig "$(wp "$kubeconfig")" --namespace kube-system \
  --set image.digest="$traefik_digest" --set versionOverride="$traefik_version" \
  --set service.spec.type=NodePort --set ports.web.nodePort=30080 --set ports.websecure.expose.default=false \
  --wait --timeout 10m >/dev/null
kc wait --for=condition=established crd/middlewares.traefik.io --timeout=60s

step "dev overlay"
tmp=$(mktemp -d)
trap 'stop_seed; rm -rf "$tmp"' EXIT
cp -R "$root/k8s" "$tmp/k8s"
sed -i '/^  - tls$/d' "$tmp/k8s/overlays/dev/kustomization.yaml"
! grep -qE '^[[:space:]]*- \.?/?tls$' "$tmp/k8s/overlays/dev/kustomization.yaml" || die "component tls não foi removido"
sed -i '/^  - postgres-backup\.yaml$/d' "$tmp/k8s/base/kustomization.yaml"
! grep -q 'postgres-backup\.yaml' "$tmp/k8s/base/kustomization.yaml" || die "o CronJob de backup não foi removido"
crd="$work/servicemonitors.yaml"
curl -fsSL --retry 3 -o "$(wp "$crd")" "https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/$prometheus_operator_version/example/prometheus-operator-crd/monitoring.coreos.com_servicemonitors.yaml"
echo "$servicemonitor_crd_sha256  $crd" | sha256sum -c -
retry kc apply --server-side -f "$(wp "$crd")" >/dev/null
retry kc apply -f "$(wp "$tmp/k8s/overlays/dev/namespace.yaml")" >/dev/null
create_secret() {
  kc -n tasks-dev create secret generic postgres \
    --from-literal=password="$(openssl rand -hex 16)" \
    --from-literal=superuser-password="$(openssl rand -hex 16)" \
    --dry-run=client -o yaml | kc apply -f - >/dev/null
}
retry create_secret
create_api_secret() {
  kc -n tasks-dev create secret generic postgres-api \
    --from-literal=password="$(openssl rand -hex 16)" \
    --dry-run=client -o yaml | kc apply -f - >/dev/null
}
retry create_api_secret
retry kc apply -k "$(wp "$tmp/k8s/overlays/dev")" >/dev/null
kc -n tasks-dev rollout status statefulset/postgres --timeout=300s
kube_ctx=$(kc config current-context)
KUBECONFIG="$(wp "$kubeconfig")" bash "$root/scripts/app-role.sh" tasks-dev "$kube_ctx"
kc -n tasks-dev rollout status deployment/tasks-api --timeout=300s

step "smoke"
bash "$root/scripts/smoke.sh" "http://$w_ip:30080" tasks.dev.localhost
smoke_at=$(( $(date +%s) - start ))

step "networkpolicy"
bash "$here/netpol-check.sh" "$kubeconfig"

step "pronto: nós Ready em ${ready_at}s, smoke OK em ${smoke_at}s"
echo "kubeconfig: $kubeconfig"
echo "uso: kubectl --kubeconfig $kubeconfig get nodes"
