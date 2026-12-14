#!/usr/bin/env bash
set -euo pipefail

dest="${OFFSITE_DIR:?defina OFFSITE_DIR com a pasta de destino}"
recipients="${AGE_RECIPIENTS_FILE:-$HOME/.config/homelab-k8s/age-recipient.txt}"
age_bin="${AGE:-age}"
keep="${KEEP:-14}"
ctx="${CONTEXT:-k3d-homelab}"
state="${TF_STATE:-$(dirname "$0")/../infra/terraform/terraform.tfstate}"
metrics_node="${METRICS_NODE:-k3d-homelab-server-0}"
textfile_dir=/var/lib/node-exporter/textfile
if [ "$#" -eq 0 ]; then set -- tasks-dev tasks-prod; fi

mkdir -p "$dest"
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

if [ -s "$state" ]; then
  mkdir -p "$dest/terraform"
  sum=$(sha256sum "$state" | cut -d' ' -f1)
  if [ "$sum" != "$(cat "$dest/terraform/last.sha256" 2>/dev/null || true)" ]; then
    target="$dest/terraform/terraform-$(date -u +%Y%m%dT%H%M%SZ).tfstate.age"
    encrypt "$state" "$target"
    echo "$sum" >"$dest/terraform/last.sha256"
    copied=$((copied + 1))
    echo "terraform/$(basename "$target")"
  fi
  prune "$dest/terraform" 'terraform-*.tfstate.age'
fi

backup_namespace() {
  local ns=$1 pv node dir list f target
  pv=$(kubectl get pvc postgres-backups -n "$ns" --context "$ctx" -o jsonpath='{.spec.volumeName}') || return 1
  node=$(kubectl get pv "$pv" --context "$ctx" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}') || return 1
  dir=$(kubectl get pv "$pv" --context "$ctx" -o jsonpath='{.spec.local.path}') || return 1
  [ -n "$node" ] && [ -n "$dir" ] || return 1
  list=$(MSYS_NO_PATHCONV=1 docker exec "$node" ls -1 "$dir") || return 1
  mkdir -p "$dest/$ns"

  for f in $(printf '%s\n' "$list" | grep -E '^tasks-[0-9TZ]+\.dump$' || true); do
    target="$dest/$ns/$f.age"
    [ -e "$target" ] && continue
    MSYS_NO_PATHCONV=1 docker cp "$node:$dir/$f" "$(hostpath "$tmp")" || return 1
    test -s "$tmp/$f" || return 1
    encrypt "$tmp/$f" "$target" || return 1
    rm -f "$tmp/$f"
    copied=$((copied + 1))
    echo "$ns/$f.age"
  done
  prune "$dest/$ns" 'tasks-*.dump.age'
}

for ns in "$@"; do
  if ! backup_namespace "$ns"; then
    log "falha em $ns"
    failed=$((failed + 1))
  fi
done

log "copied=$copied failed=$failed namespaces=$*"
if [ "$failed" -ne 0 ]; then exit 1; fi
now=$(date -u +%s)
printf '%s\n' \
  "# HELP homelab_offsite_backup_last_success_timestamp_seconds Unix time of the last off-site copy that finished without failures." \
  "# TYPE homelab_offsite_backup_last_success_timestamp_seconds gauge" \
  "homelab_offsite_backup_last_success_timestamp_seconds $now" |
  MSYS_NO_PATHCONV=1 docker exec -i "$metrics_node" sh -c \
    "mkdir -p $textfile_dir && cat >$textfile_dir/offsite_backup.prom.tmp && mv $textfile_dir/offsite_backup.prom.tmp $textfile_dir/offsite_backup.prom" ||
  { log "cópia concluída, mas a métrica não foi gravada em $metrics_node"; exit 1; }
date -u -d "@$now" +%Y-%m-%dT%H:%M:%SZ >"$dest/last-success"
