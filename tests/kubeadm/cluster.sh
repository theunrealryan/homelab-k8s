#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
. tests/kubeadm/lib.sh

image_name=noble-server-cloudimg-amd64.img
image_sha256=8b30889c4dd7210ebb9a875fb57ea0a678064afcbeea2c73fc921352dacf8757
bridge=br-hostonly
[ -w /dev/kvm ] || die "/dev/kvm não existe ou não aceita escrita neste runner"

step "imagem base e rede host-only"
mkdir -p "$work"
curl -fsSL --retry 3 -o "$work/$image_name" "$ova_base/$image_name"
echo "$image_sha256  $work/$image_name" | sha256sum -c -
sudo ip link add "$bridge" type bridge
sudo ip addr add "$hostonly_gateway/24" dev "$bridge"
sudo ip link set "$bridge" up
sudo iptables -I FORWARD -i "$bridge" -o "$bridge" -j ACCEPT

mac() { sed 's/../&:/g; s/:$//' <<<"$1"; }
create_vm() {
  local name=$1 mem=$2 ssh_port=$3 mac_nat=$4 mac_ho=$5
  qemu-img create -q -f qcow2 -F qcow2 -b "$work/$image_name" "$work/$name.qcow2" 20G
  sudo ip tuntap add "tap-$name" mode tap user "$USER"
  sudo ip link set "tap-$name" master "$bridge" up
  cat >"$work/$name.args" <<ARGS
-name $name -accel kvm -cpu host -smp $vm_cpus -m $mem -display none
-drive file=$work/$name.qcow2,if=virtio
-netdev user,id=nat,hostfwd=tcp:127.0.0.1:$ssh_port-:22
-device virtio-net-pci,netdev=nat,mac=$(mac "$mac_nat")
-netdev tap,id=hostonly,ifname=tap-$name,script=no,downscript=no
-device virtio-net-pci,netdev=hostonly,mac=$(mac "$mac_ho")
-smbios type=1,serial=ds=nocloud;s=http://10.0.2.2:8000/$name/
-serial file:$work/serial-$name.log
-daemonize -pidfile $work/$name.pid
ARGS
}
vbm() {
  local args
  case "$1" in
    startvm)
      read -r -d '' -a args <"$work/$2.args" || true
      qemu-system-x86_64 "${args[@]}"
      ;;
    controlvm) kill "$(cat "$work/$2.pid")" ;;
    *) die "comando do VBoxManage sem equivalente no ensaio: $*" ;;
  esac
}

export python_bin=python3 w_mem=2560
eval "$(slice '/^step "chave ssh e seeds"/,/^create_vm() {/' | sed '$d')"
eval "$(slice '/^step "VMs"/,$')"
expect "versão de partida do kubelet em $cp_name e $w_name" "v$k8s_version v$k8s_version" \
  "$(kc get nodes -o jsonpath='{.items[*].status.nodeInfo.kubeletVersion}')"
