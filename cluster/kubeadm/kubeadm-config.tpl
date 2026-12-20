apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
bootstrapTokens:
  - ttl: 10m
localAPIEndpoint:
  advertiseAddress: @NODE_IP@
  bindPort: 6443
nodeRegistration:
  name: @HOSTNAME@
@PREFLIGHT@
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: v@K8S_VERSION@
networking:
  podSubnet: @POD_CIDR@
