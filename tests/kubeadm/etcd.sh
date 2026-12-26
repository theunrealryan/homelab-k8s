#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
. tests/kubeadm/lib.sh

snap=/var/backups/etcd/ensaio.db
later='^sleep 3600'
web='^httpd -f'

marker() {
  local out
  out=$(on_cp "sudo kubectl --kubeconfig /etc/kubernetes/super-admin.conf get $1 $2 -o jsonpath={.metadata.uid}" 2>&1) || true
  case "$out" in *"\"$2\" not found"*) echo ausente ;; *) echo "$out" ;; esac
}
markers() { echo "A=$(marker configmap drill-a) B=$(marker configmap drill-b)"; }
pids() { on_w "pgrep -f '$1'"; }
old_web_gone() { [ "$(kc get pods -l app=web -o name | wc -l)" -eq 2 ]; }
stopped() { on_w "pgrep -f '$1' >/dev/null; test \$? -eq 1"; }
control_plane_stopped() { on_cp "pgrep -f '^(etcd|kube-apiserver|kube-controller-manager|kube-scheduler) ' >/dev/null; test \$? -eq 1"; }
api_ready() { [ "$(curl -sk -m 2 -o /dev/null -w '%{http_code}' "https://$cp_ip:6443/readyz")" = 200 ]; }
renewed() {
  local at
  at=$(kc -n kube-node-lease get lease "$1" -o jsonpath='{.spec.renewTime}') && [ "$(date -d "$at" +%s%3N)" -gt "$api_at" ]
}
verify() { on_cp "sudo sha256sum -c $1.sha256" && etcd_tool etcdutl snapshot status "$1" -w table; }
stop_control_plane() {
  on_cp "sudo sh -c 'mkdir -p $parked && mv $manifests/*.yaml $parked/'"
  wait_for 120 control_plane_stopped
}
set_member_aside() {
  on_cp "sudo sh -c 'mv /var/lib/etcd/member /var/lib/etcd-member-\$(date +%Y%m%d-%H%M%S) && test -z \"\$(ls -A /var/lib/etcd)\"'"
}
start_control_plane() {
  on_cp "sudo sh -c 'mv $parked/*.yaml $manifests/ && systemctl restart kubelet'"
  on_w "sudo systemctl restart kubelet"
  wait_for 300 api_ready
  api_at=$(now_ms)
}
restore() {
  local name peers advertise
  flag() { on_cp "sudo sed -n 's/^ *- --$1=//p' $parked/etcd.yaml"; }
  name=$(flag name) peers=$(flag initial-cluster) advertise=$(flag initial-advertise-peer-urls)
  etcd_tool etcdutl snapshot restore "$1" --data-dir "$2" --name "$name" --initial-cluster "$peers" \
    --initial-advertise-peer-urls "$advertise" --bump-revision 1000000000 --mark-compacted
}

kc rollout restart deployment/web
kc rollout status deployment/web --timeout=180s
wait_for 60 old_web_gone
step "snapshot com A, depois B"
kc create configmap drill-a --from-literal=quando=antes
etcdctl snapshot save "$snap" >/dev/null 2>&1
on_cp "sudo sh -c 'sha256sum $snap >$snap.sha256'"
etcd_tool etcdutl snapshot status "$snap" -w json | jq -r '"== snapshot: revisão \(.revision), \(.totalKey) chaves, \(.totalSize) bytes"'
kc create configmap drill-b --from-literal=quando=depois
kc create deployment depois --image="$local_path_helper_image" -- sleep 3600
kc rollout status deployment/depois --timeout=120s
uid_a=$(marker configmap drill-a)
[[ "$uid_a" =~ ^[0-9a-f-]{36}$ ]] || die "não li o UID de A: $uid_a"
restored="A=$uid_a B=ausente"
[ "$(markers)" != "$restored" ] || die "a conferência já passa com B no ar"
echo "ok: controle: a conferência do restore reprova antes da perda, porque B existe"
rv_before=$(kc get configmap drill-b -o jsonpath='{.metadata.resourceVersion}')
later_pid=$(pids "$later")
web_pid=$(pids "$web") || die "nenhuma réplica da aplicação roda no $w_name"

probe_all
step "perda do etcd"
lost_at=$(now_ms)
stop_control_plane
if api_ready; then die "a API respondeu sem etcd"; fi
expect "processo do pod criado depois do snapshot segue vivo com a API fora, PID" "$later_pid" "$(pids "$later")"
on_cp "sudo sh -c 'cp $snap $snap.ruim && dd if=/dev/urandom of=$snap.ruim bs=4096 seek=100 count=1 conv=notrunc status=none && sed s/ensaio.db/ensaio.db.ruim/ $snap.sha256 >$snap.ruim.sha256'"
if out=$(verify "$snap.ruim" 2>&1); then die "a conferência aceitou o snapshot corrompido"; fi
grep -q 'ruim: FAILED' <<<"$out" || die "a conferência do snapshot corrompido falhou por outro motivo: $out"
if out=$(restore "$snap.ruim" /tmp/ruim 2>&1); then die "o etcdutl aceitou o snapshot corrompido"; fi
grep -q 'expected sha256' <<<"$out" || die "o snapshot corrompido falhou por outro motivo: $out"
echo "ok: controle: snapshot com 4 KiB trocados é recusado pela conferência e pelo etcdutl, com o diretório do etcd ainda no lugar"
verify "$snap"
set_member_aside

step "restore"
restore_at=$(now_ms)
restore "$snap" /var/lib/etcd
echo "== etcdutl snapshot restore: $(since "$restore_at") s"
start_control_plane
echo "== API de volta $(since "$restore_at") s depois do início do restore e $(since "$lost_at") s depois da perda"
expect "A volta com o mesmo UID e B não existe" "$restored" "$(markers)"
wait_for 180 stopped "$later"
echo "== processo do pod criado depois do snapshot parado $(since "$api_at") s depois da API"
expect "Deployment criado depois do snapshot" "ausente" "$(marker deployment depois)"
wait_for 120 renewed "$cp_name"
wait_for 120 renewed "$w_name"
echo "ok: kubelet dos dois nós renova o Lease $(since "$api_at") s depois da API"
kc wait --for=condition=Ready node --all --timeout=120s
kc scale deployment/web --replicas=3
kc rollout status deployment/web --timeout=180s
expect "réplicas prontas depois de escalar de 2 para 3" 3 "$(kc get deployment web -o jsonpath='{.status.readyReplicas}')"
echo "== Deployment escalado $(since "$api_at") s depois da API"
kc create configmap drill-c --from-literal=quando=restaurado
rv_after=$(kc get configmap drill-c -o jsonpath='{.metadata.resourceVersion}')
[ "$((rv_after - rv_before))" -gt 900000000 ] || die "o salto de revisão não foi aplicado: $rv_before para $rv_after"
echo "ok: a revisão saltou: $rv_before antes da perda, $rv_after depois do restore"
web_now=$(pids "$web")
for pid in $web_pid; do grep -qx "$pid" <<<"$web_now" || die "o restore reiniciou o processo $pid, que já estava no snapshot"; done
echo "ok: a aplicação que estava no snapshot não reiniciou, PID $(xargs <<<"$web_pid")"
bash "$root/scripts/smoke.sh" "http://$w_ip:30080" tasks.dev.localhost
bash "$here/netpol-check.sh" "$kubeconfig"
echo "ok: NetworkPolicy bloqueia e permite depois do restore"
end=$(now_ms)
measure api "$lost_at" "$end" "da perda ao fim das conferências"
for name in web tasks; do
  measure "$name" "$lost_at" "$end" "da perda ao fim das conferências"
  steady "$name"
done

step "controle: etcd vazio, sem restore"
pids "$web" >/dev/null || die "sem processo da aplicação para observar"
stop_control_plane
set_member_aside
start_control_plane
expect "sem restore a conferência reprova, A também sumiu" "A=ausente B=ausente" "$(markers)"
out=$(kc get nodes 2>&1) || true
echo "== admin.conf com etcd vazio: $(head -1 <<<"$out")"
wait_for 120 stopped "$web"
echo "== com etcd vazio o kubelet do $w_name parou a aplicação $(since "$api_at") s depois da API"
sleep 5
measure web "$api_at" "$(now_ms)" "com etcd vazio"
[ "$bad" -gt 0 ] || die "a sonda da aplicação não viu a queda; o zero de falhas dela não prova nada"
echo "ok: controle: a sonda da aplicação registra a queda"
