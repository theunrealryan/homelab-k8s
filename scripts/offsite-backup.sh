#!/usr/bin/env bash
set -euo pipefail

dest="${OFFSITE_DIR:?defina OFFSITE_DIR com a pasta de destino}"
recipients="${AGE_RECIPIENTS_FILE:-$HOME/.config/homelab-k8s/age-recipient.txt}"
age_bin="${AGE:-age}"
keep="${KEEP:-14}"
ctx="${CONTEXT:-k3d-homelab}"
if [ "$#" -eq 0 ]; then set -- tasks-dev tasks-prod; fi

test -s "$recipients"

hostpath() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

copied=0
for ns in "$@"; do
  pv=$(kubectl get pvc postgres-backups -n "$ns" --context "$ctx" -o jsonpath='{.spec.volumeName}')
  node=$(kubectl get pv "$pv" --context "$ctx" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')
  dir=$(kubectl get pv "$pv" --context "$ctx" -o jsonpath='{.spec.local.path}')
  mkdir -p "$dest/$ns"

  for f in $(MSYS_NO_PATHCONV=1 docker exec "$node" ls -1 "$dir" | grep -E '^tasks-[0-9TZ]+\.dump$'); do
    target="$dest/$ns/$f.age"
    [ -e "$target" ] && continue
    MSYS_NO_PATHCONV=1 docker cp "$node:$dir/$f" "$(hostpath "$tmp")"
    test -s "$tmp/$f"
    "$age_bin" -R "$recipients" -o "$target.partial" "$tmp/$f"
    mv "$target.partial" "$target"
    rm -f "$tmp/$f"
    copied=$((copied + 1))
    echo "$ns/$f.age"
  done

  ls -1r "$dest/$ns"/tasks-*.dump.age 2>/dev/null | tail -n +"$((keep + 1))" | xargs -r rm -f --
done

state="${TF_STATE:-$(dirname "$0")/../infra/terraform/terraform.tfstate}"
if [ -s "$state" ]; then
  mkdir -p "$dest/terraform"
  sum=$(sha256sum "$state" | cut -d' ' -f1)
  if [ "$sum" != "$(cat "$dest/terraform/last.sha256" 2>/dev/null || true)" ]; then
    target="$dest/terraform/terraform-$(date -u +%Y%m%dT%H%M%SZ).tfstate.age"
    "$age_bin" -R "$recipients" -o "$target.partial" "$state"
    mv "$target.partial" "$target"
    echo "$sum" >"$dest/terraform/last.sha256"
    copied=$((copied + 1))
    echo "terraform/$(basename "$target")"
  fi
  ls -1r "$dest/terraform"/terraform-*.tfstate.age 2>/dev/null | tail -n +"$((keep + 1))" | xargs -r rm -f --
fi

echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) copied=$copied namespaces=$*" | tee -a "$dest/offsite-backup.log"
