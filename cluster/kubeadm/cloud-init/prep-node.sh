#!/usr/bin/env bash
set -euo pipefail

: "${NODE_IP:?}" "${ROLE:?}" "${K8S_VERSION:?}" "${K8S_MINOR:?}" "${K8S_KEY_FINGERPRINT:?}" "${CONTAINERD_VERSION:?}"
export DEBIAN_FRONTEND=noninteractive

swapoff -a
sed -i '/[[:space:]]swap[[:space:]]/s/^/#/' /etc/fstab

printf 'overlay\nbr_netfilter\n' >/etc/modules-load.d/k8s.conf
modprobe overlay
modprobe br_netfilter
printf 'net.ipv4.ip_forward=1\nnet.bridge.bridge-nf-call-iptables=1\nnet.bridge.bridge-nf-call-ip6tables=1\n' >/etc/sysctl.d/k8s.conf
sysctl --system >/dev/null

apt-get update -qq
apt-get install -y -qq apt-transport-https ca-certificates curl gpg "containerd=${CONTAINERD_VERSION}"
apt-mark hold containerd

install -d -m 0755 /etc/apt/keyrings
curl -fsSL --retry 5 -o /tmp/k8s-release.key "https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/Release.key"
test "$(gpg --show-keys --with-colons /tmp/k8s-release.key | grep -c '^pub:')" -eq 1
fingerprint=$(gpg --show-keys --with-colons /tmp/k8s-release.key | awk -F: '/^fpr:/ {print $10; exit}')
test "$fingerprint" = "$K8S_KEY_FINGERPRINT"
gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg /tmp/k8s-release.key
rm -f /tmp/k8s-release.key
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/ /" >/etc/apt/sources.list.d/kubernetes.list
apt-get update -qq
apt-get install -y -qq "kubelet=${K8S_VERSION}-*" "kubeadm=${K8S_VERSION}-*" "kubectl=${K8S_VERSION}-*"
apt-mark hold kubelet kubeadm kubectl

install -d -m 0755 /etc/containerd
containerd config default >/etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
test "$(grep -c 'SystemdCgroup = true' /etc/containerd/config.toml)" -eq 1
systemctl enable containerd
systemctl restart containerd

echo "KUBELET_EXTRA_ARGS=--node-ip=${NODE_IP}" >/etc/default/kubelet
systemctl enable kubelet

if [ "$ROLE" = control-plane ]; then
  kubeadm config images pull --kubernetes-version "v${K8S_VERSION}"
fi

touch /etc/cloud/cloud-init.disabled
touch /var/lib/prep-node.done
