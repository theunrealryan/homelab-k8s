#!/usr/bin/env bash
set -euo pipefail

dest="${OFFSITE_DIR:?defina OFFSITE_DIR com a pasta de destino}"
recipients="${AGE_RECIPIENTS_FILE:-$HOME/.config/homelab-k8s/age-recipient.txt}"
age_bin="${AGE:-age}"
keep="${KEEP:-14}"
wait_minutes="${WAIT_MINUTES:-60}"
ctx="${CONTEXT:-k3d-homelab}"
state="${TF_STATE-$(dirname "$0")/../infra/terraform/terraform.tfstate}"
metrics_node="${METRICS_NODE:-k3d-homelab-server-0}"
textfile_dir=/var/lib/node-exporter/textfile
dump_re='^tasks-[0-9]{8}T[0-9]{6}Z\.dump'
if [ "$#" -eq 0 ]; then set -- tasks-dev tasks-prod; fi

[ -d "$dest" ] || { echo "OFFSITE_DIR não existe: $dest (crie a pasta dentro da área sincronizada)" >&2; exit 1; }
[[ $keep =~ ^[1-9][0-9]*$ ]] || { echo "KEEP deve ser um inteiro maior que zero: $keep" >&2; exit 1; }
[[ $wait_minutes =~ ^[0-9]+$ ]] || { echo "WAIT_MINUTES deve ser um inteiro: $wait_minutes" >&2; exit 1; }
log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" | tee -a "$dest/offsite-backup.log"; }
trap 'log "erro na linha $LINENO"' ERR

test -s "$recipients"

hostpath() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find "$dest" -type f -name '*.partial' -delete

encrypt() {
  "$age_bin" -R "$recipients" -o "$2.partial" "$1" && mv "$2.partial" "$2"
}

prune() {
  find "$1" -maxdepth 1 -type f -name "$2" | sort -r | tail -n +"$((keep + 1))" | while IFS= read -r old; do rm -f -- "$old"; done
}

copied=0
failed=0

backup_state() {
  local sum target
  if [ -z "$state" ]; then
    log "cópia do state desativada (TF_STATE vazio)"
    return 0
  fi
  [ -s "$state" ] || { log "state do Terraform ausente ou vazio: $state (TF_STATE= vazio desativa a cópia)"; return 1; }
  mkdir -p "$dest/terraform" || return 1
  sum=$(sha256sum "$state" | cut -d' ' -f1) || return 1
  if [ "$sum" != "$(cat "$dest/terraform/last.sha256" 2>/dev/null || true)" ]; then
    target="$dest/terraform/terraform-$(date -u +%Y%m%dT%H%M%SZ).tfstate.age"
    encrypt "$state" "$target" || return 1
    echo "$sum" >"$dest/terraform/last.sha256" || return 1
    copied=$((copied + 1))
    echo "terraform/$(basename "$target")"
  fi
  prune "$dest/terraform" 'terraform-*.tfstate.age'
}

if ! backup_state; then
  log "falha no state do Terraform"
  failed=$((failed + 1))
fi

dump_time() {
  local name=${1#tasks-}
  date -u -d "${name:0:4}-${name:4:2}-${name:6:2}T${name:9:2}:${name:11:2}:${name:13:2}Z" +%s
}

find_dumps() {
  local ns=$1 pv list
  pv=$(kubectl get pvc postgres-backups -n "$ns" --context "$ctx" -o jsonpath='{.spec.volumeName}') || return 1
  node=$(kubectl get pv "$pv" --context "$ctx" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}') || return 1
  dir=$(kubectl get pv "$pv" --context "$ctx" -o jsonpath='{.spec.local.path}') || return 1
  [ -n "$node" ] && [ -n "$dir" ] || return 1
  list=$(MSYS_NO_PATHCONV=1 docker exec "$node" ls -1 "$dir") || return 1
  dumps=$(printf '%s\n' "$list" | grep -E "$dump_re\$" | sort || true)
}

has_recent_dump() {
  find_dumps "$1" 2>/dev/null && [ -n "$dumps" ] &&
    [ "$(($(date +%s) - $(dump_time "$(tail -n 1 <<<"$dumps")")))" -lt 86400 ]
}

copy_dump() {
  MSYS_NO_PATHCONV=1 docker cp "$node:$dir/$1" "$(hostpath "$tmp")" || return 1
  test -s "$tmp/$1" || return 1
  encrypt "$tmp/$1" "$2" || return 1
  rm -f "$tmp/$1"
}

backup_namespace() {
  local ns=$1 f target bad=0
  find_dumps "$ns" || return 1
  mkdir -p "$dest/$ns"

  for f in $dumps; do
    target="$dest/$ns/$f.age"
    [ -e "$target" ] && continue
    if ! copy_dump "$f" "$target"; then
      log "falha ao copiar $ns/$f"
      bad=1
      continue
    fi
    copied=$((copied + 1))
    echo "$ns/$f.age"
  done
  prune "$dest/$ns" 'tasks-*.dump.age'
  [ "$bad" -eq 0 ]
}

wait_end=$(($(date +%s) + wait_minutes * 60))
waiting=0
for ns in "$@"; do
  until has_recent_dump "$ns"; do
    if [ "$(date +%s)" -ge "$wait_end" ]; then break; fi
    if [ "$waiting" -eq 0 ]; then
      log "esperando o cluster e um dump de menos de 24 h em $ns, por até $wait_minutes min"
      waiting=1
    fi
    sleep 15
  done
done

for ns in "$@"; do
  if ! backup_namespace "$ns"; then
    log "falha em $ns"
    failed=$((failed + 1))
  fi
done

newest_dump_time() {
  local name
  name=$(find "$dest/$1" -maxdepth 1 -type f -printf '%f\n' | grep -E "$dump_re\.age\$" | sort -r | head -n 1 || true)
  if [ -z "$name" ]; then
    echo 0
    return
  fi
  dump_time "$name"
}

log "copied=$copied failed=$failed namespaces=$*"
if [ "$failed" -ne 0 ]; then exit 1; fi
now=$(date -u +%s)
metrics=$(printf '%s\n' \
  "# HELP homelab_offsite_backup_last_success_timestamp_seconds Unix time of the last off-site copy that finished without failures." \
  "# TYPE homelab_offsite_backup_last_success_timestamp_seconds gauge" \
  "homelab_offsite_backup_last_success_timestamp_seconds $now" \
  "# HELP homelab_offsite_backup_newest_dump_timestamp_seconds Creation time of the newest database dump in the off-site folder, taken from its file name." \
  "# TYPE homelab_offsite_backup_newest_dump_timestamp_seconds gauge")
for ns in "$@"; do
  newest=$(newest_dump_time "$ns")
  metrics+=$'\n'"homelab_offsite_backup_newest_dump_timestamp_seconds{source_namespace=\"$ns\"} $newest"
done
printf '%s\n' "$metrics" |
  MSYS_NO_PATHCONV=1 docker exec -i "$metrics_node" sh -c \
    "mkdir -p $textfile_dir && cat >$textfile_dir/offsite_backup.prom.tmp && mv $textfile_dir/offsite_backup.prom.tmp $textfile_dir/offsite_backup.prom" ||
  { log "cópia concluída, mas a métrica não foi gravada em $metrics_node"; exit 1; }
date -u -d "@$now" +%Y-%m-%dT%H:%M:%SZ >"$dest/last-success"
