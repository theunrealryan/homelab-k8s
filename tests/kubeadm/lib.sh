#!/usr/bin/env bash
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "este ensaio destrói o etcd de propósito e só roda num runner hospedado do GitHub Actions" >&2
  exit 1
fi

root=$PWD
here="$root/cluster/kubeadm"
export work="$here/.work"

slice() { sed -n "$1p" "$here/up.sh"; }
eval "$(slice '/^k8s_version=/,/^}/')"
eval "$(slice '/^ssh_opts=/,/^node_ssh()/')"
eval "$(slice '/^kubeconfig=/,/^kc()/')"
: "${k8s_version:?}" "${hostonly_gateway:?}" "${ova_base:?}" "${vm_cpus:?}" "${local_path_helper_image:?}"
: "${cp_name:?}" "${cp_ip:?}" "${cp_port:?}" "${w_name:?}" "${w_ip:?}" "${w_port:?}" "${ssh_opts:?}" "${kubeconfig:?}"

on_cp() { node_ssh "$cp_port" "$@"; }
on_w() { node_ssh "$w_port" "$@"; }
now_ms() { date +%s%3N; }
since() { awk -v ms="$(($(now_ms) - $1))" 'BEGIN {printf "%.1f", ms / 1000}'; }
expect() {
  [ "$2" = "$3" ] || die "$1: esperado \"$2\", veio \"$3\""
  echo "ok: $1: $3"
}
wait_for() {
  local limit=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$limit" ] || die "não aconteceu no prazo: $*"
    sleep 1
  done
}

export manifests=/etc/kubernetes/manifests parked=/etc/kubernetes/manifests-parados
etcd_tool() {
  on_cp "image=\$(sudo sh -c 'cat $manifests/etcd.yaml $parked/etcd.yaml 2>/dev/null' | sed -n 's/^ *image: *//p')
  sudo ctr -n k8s.io run --rm --net-host \
    --mount type=bind,src=/etc/kubernetes/pki/etcd,dst=/etc/kubernetes/pki/etcd,options=rbind:ro \
    --mount type=bind,src=/var/backups/etcd,dst=/var/backups/etcd,options=rbind:rw \
    --mount type=bind,src=/var/lib/etcd,dst=/var/lib/etcd,options=rbind:rw \
    \$image etcd-tool-$(now_ms) $*"
}
etcdctl() {
  etcd_tool etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/healthcheck-client.crt --key=/etc/kubernetes/pki/etcd/healthcheck-client.key "$@"
}

probe() {
  local name=$1 at code
  shift
  while :; do
    at=$(now_ms)
    code=$(curl -sk -o /dev/null -m 1 -w '%{http_code}' "$@") || true
    echo "$at $code" >>"$work/probe-$name.log"
    sleep 0.2
  done
}
probe_all() {
  trap 'kill $(jobs -p) 2>/dev/null || true' EXIT
  probe api "https://$cp_ip:6443/readyz" &
  probe web "http://$cp_ip:30090/" &
  probe tasks -H 'Host: tasks.dev.localhost' "http://$w_ip:30080/ready" &
  sleep 3
}
measure() {
  local at
  read -r total bad gap down at < <(awk -v from="$2" -v to="$3" '
    function ok(t) {if (t - last > gap) {gap = t - last; at = last}; last = t}
    BEGIN {last = from}
    $1 < from || $1 > to {next}
    {n++}
    $2 == 200 {ok($1); if (since) sum += $1 - since; since = 0; next}
    {bad++; if (!since) since = $1}
    END {ok(to); if (since) sum += to - since; printf "%d %d %.1f %.1f %d\n", n, bad, gap / 1000, sum / 1000, at / 1000}
  ' "$work/probe-$1.log")
  echo "== $1, $4: $total requisições, $bad falhas, maior buraco $gap s a partir de $(date -d "@$at" +%T), soma sem resposta $down s"
}
steady() { awk -v gap="$gap" -v down="$down" 'BEGIN {exit !(gap <= 3 && down <= 3)}' || die "$1 passou $down s sem responder, $gap s seguidos; o limite é 3 s"; }
