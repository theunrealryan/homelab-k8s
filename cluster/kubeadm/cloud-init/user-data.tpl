#cloud-config
hostname: @HOSTNAME@
manage_etc_hosts: true
ssh_pwauth: false
ssh_authorized_keys:
  - @SSH_KEY@
package_update: false
package_upgrade: false
write_files:
  - path: /etc/netplan/60-hostonly.yaml
    permissions: "0600"
    content: |
      network:
        version: 2
        ethernets:
          hostonly:
            match:
              macaddress: "@MAC_HOSTONLY@"
            dhcp4: false
            dhcp6: false
            addresses:
              - @NODE_IP@/24
  - path: /usr/local/sbin/prep-node.sh
    permissions: "0755"
    content: |
@PREP_NODE@
runcmd:
  - [netplan, apply]
  - [env, "NODE_IP=@NODE_IP@", "ROLE=@ROLE@", "K8S_VERSION=@K8S_VERSION@", "K8S_MINOR=@K8S_MINOR@", "K8S_KEY_FINGERPRINT=@K8S_KEY_FINGERPRINT@", "CONTAINERD_VERSION=@CONTAINERD_VERSION@", bash, /usr/local/sbin/prep-node.sh]
