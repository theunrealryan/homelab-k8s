#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
. tests/kubeadm/lib.sh

target="${K8S_TARGET:?}"
minor="${target%.*}"

versions() {
  local api kubelets etcd
  api=$(kc version -o json | jq -r .serverVersion.gitVersion)
  kubelets=$(kc get nodes -o json | jq -r '[.items[] | .metadata.name + " " + .status.nodeInfo.kubeletVersion] | join(", ")')
  etcd=$(etcdctl endpoint status -w json | jq -r '.[0].Status.version')
  echo "apiserver $api, kubelet $kubelets, etcd $etcd"
}
expected() {
  local etcd
  etcd=$(on_cp "kubeadm config images list --kubernetes-version v$1" | sed -n 's|.*/etcd:\([0-9.]*\)-.*|\1|p')
  echo "apiserver v$1, kubelet $cp_name v$1, $w_name v$1, etcd $etcd"
}
install() {
  local port=$1 pkgs="" pkg
  shift
  for pkg in "$@"; do pkgs+=" $pkg=$target-*"; done
  node_ssh "$port" "sudo sh -c 'apt-mark unhold $* && apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq$pkgs && apt-mark hold $*'" \
    >"$work/apt.log" 2>&1 || { tail -20 "$work/apt.log" >&2; die "apt falhou para $*"; }
}
new_kubelet() { [ "$(kc get node "$1" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null)" = "v$target" ]; }
upgrade_kubelet() {
  local name=$1 port=$2
  shift 2
  kc drain "$name" --ignore-daemonsets --delete-emptydir-data --timeout=300s
  install "$port" kubelet "$@"
  node_ssh "$port" "sudo systemctl daemon-reload && sudo systemctl restart kubelet"
  wait_for 180 new_kubelet "$name"
  kc wait --for=condition=Ready "node/$name" --timeout=180s
  kc uncordon "$name"
}

step "aplicação de sonda"
kc apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      terminationGracePeriodSeconds: 10
      tolerations: [{key: node-role.kubernetes.io/control-plane, effect: NoSchedule}]
      topologySpreadConstraints:
        - {maxSkew: 1, topologyKey: kubernetes.io/hostname, whenUnsatisfiable: ScheduleAnyway, labelSelector: {matchLabels: {app: web}}}
      containers:
        - name: web
          image: $local_path_helper_image
          command: [sh, -c, "mkdir /tmp/www && echo ok >/tmp/www/index.html && exec httpd -f -p 8080 -h /tmp/www"]
          readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 2}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: web}
spec: {minAvailable: 1, selector: {matchLabels: {app: web}}}
---
apiVersion: v1
kind: Service
metadata: {name: web}
spec: {type: NodePort, selector: {app: web}, ports: [{port: 80, targetPort: 8080, nodePort: 30090}]}
YAML
kc rollout status deployment/web --timeout=180s
expect "réplicas da sonda em nós diferentes" 2 "$(kc get pods -l app=web -o json | jq '[.items[].spec.nodeName] | unique | length')"
on_cp "sudo install -d -m 0700 /var/backups/etcd"
expect "versões antes" "$(expected "$k8s_version")" "$(versions)"
etcdctl snapshot save "/var/backups/etcd/antes-do-upgrade.db" >/dev/null 2>&1

probe_all
on_cp "while :; do echo \$(date +%T) \$(sudo iptables-save -t nat 2>/dev/null | grep default/web | grep -o 'to-destination [0-9.:]*' | cut -d' ' -f2 | sort -u | xargs); sleep 1; done" >"$work/rules.log" 2>&1 &
while :; do echo "$(date +%T) $(timeout 3 kubectl --kubeconfig "$kubeconfig" get endpointslice -l kubernetes.io/service-name=web -o json 2>/dev/null | jq -c '[.items[].endpoints[]? | .nodeName + " " + .addresses[0] + " r=" + (.conditions.ready|tostring) + " s=" + (.conditions.serving|tostring)]')"; sleep 1; done >"$work/slices.log" 2>&1 &
begin=$(now_ms)
step "control plane: kubeadm $target"
for port in "$cp_port" "$w_port"; do
  node_ssh "$port" "sudo sed -i 's|/v[0-9.]*/deb/|/v$minor/deb/|' /etc/apt/sources.list.d/kubernetes.list"
done
install "$cp_port" kubeadm
on_cp "sudo kubeadm upgrade plan v$target"
applied=$(now_ms)
on_cp "sudo kubeadm upgrade apply v$target --yes"
step "kubeadm upgrade apply terminou em $(since "$applied") s"
measure api "$applied" "$(now_ms)" "durante o kubeadm upgrade apply"
[ "$bad" -gt 0 ] || die "a sonda não viu o apiserver reiniciar; ela não mede nada"
kc -n kube-system rollout status daemonset/kube-proxy --timeout=180s
upgrade_kubelet "$cp_name" "$cp_port" kubectl
step "$cp_name atualizado"

install "$w_port" kubeadm kubectl
on_w "sudo kubeadm upgrade node"
kc -n kube-system rollout restart daemonset/kube-proxy
kc -n kube-system rollout status daemonset/kube-proxy --timeout=180s
upgrade_kubelet "$w_name" "$w_port"
step "$w_name atualizado"
kc -n tasks-dev rollout status statefulset/postgres --timeout=300s
kc -n tasks-dev rollout status deployment/tasks-api --timeout=300s
bash "$root/scripts/smoke.sh" "http://$w_ip:30080" tasks.dev.localhost
end=$(now_ms)

expect "versões depois" "$(expected "$target")" "$(versions)"
measure api "$begin" "$end" "no upgrade inteiro"
measure tasks "$begin" "$end" "no upgrade inteiro"
[ "$bad" -gt 0 ] || die "a tasks-api só cabe no $w_name e não falhou com ele drenado; a sonda não mede nada"
measure web "$begin" "$end" "no upgrade inteiro"
echo "-- falhas"; awk '$2 != 200 {print "F", strftime("%T", $1 / 1000), $2}' "$work/probe-web.log"
awk '{t=$1; $1=""; if ($0 != p) print "R", t, $0; p=$0}' "$work/rules.log"
awk '{t=$1; $1=""; if ($0 != p) print "S", t, $0; p=$0}' "$work/slices.log"
awk '{c=$2 == 200 ? "up" : "down"; if (c != p) print "A", strftime("%T", $1 / 1000), c; p=c}' "$work/probe-api.log"
kc -n kube-system logs -l k8s-app=kube-proxy --prefix --timestamps --tail=-1 | sed 's/^/K /' | cut -c1-260
awk -v gap="$gap" 'BEGIN {exit !(gap <= 5)}' || die "a aplicação com 2 réplicas ficou $gap s sem responder; o limite é 5 s"
echo "ok: aplicação com 2 réplicas sem buraco acima de 5 s"
bash "$here/netpol-check.sh" "$kubeconfig"
echo "ok: NetworkPolicy bloqueia e permite depois do upgrade"
