#!/usr/bin/env bash
set -euo pipefail

ns="${1:?uso: quota.sh <namespace> [contexto]}"
ctx="${2:-k3d-homelab}"

k() {
  kubectl get "$1" --namespace "$ns" --context "$ctx" -o json
}

limitrange=$(k limitrange)
quota=$(k resourcequota)
deploy=$(k deployment/tasks-api)
sts=$(k statefulset/postgres)
cron=$(k cronjob/postgres-backup)

read -r total hard < <(printf '%s\n' "$limitrange" "$quota" "$deploy" "$sts" "$cron" | jq -rs '
  . as [$lr, $rq, $dep, $sts, $cron]
  | def milli: tostring | if endswith("m") then .[:-1] | tonumber else (tonumber * 1000) end;
  ([$lr.items[].spec.limits[] | select(.type == "Container") | .default.cpu | select(. != null)] | first // "0") as $default
  | def limit: (.resources.limits.cpu // $default) | milli;
  def pod: ([.containers[] | limit] | add) as $apps | ([(.initContainers // [])[] | limit] | max // 0) as $inits | [$apps, $inits] | max;
  ($dep.spec.strategy.rollingUpdate.maxSurge) as $surge
  | (if ($surge | type) == "number" then $surge else ((($dep.spec.replicas // 1) * ($surge | rtrimstr("%") | tonumber) / 100) | ceil) end) as $extra
  | ((($dep.spec.replicas // 1) + $extra) * ($dep.spec.template.spec | pod)
     + ($sts.spec.replicas // 1) * ($sts.spec.template.spec | pod)
     + ($cron.spec.jobTemplate.spec.template.spec | pod)) as $total
  | ([$rq.items[].spec.hard["limits.cpu"] | select(. != null)] | first | milli) as $hard
  | "\($total) \($hard)"' | tr -d '\r')

echo "limits.cpu com a API em rollout e o job de backup no ar: ${total}m de ${hard}m"
if [ "$total" -gt "$hard" ]; then
  echo "o rollout da API durante o job de backup não cabe na quota de $ns" >&2
  exit 1
fi
