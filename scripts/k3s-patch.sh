#!/usr/bin/env bash
set -euo pipefail

config="${1:-$(dirname "$0")/../cluster/k3d.yaml}"
channels=https://update.k3s.io/v1-release/channels

fail() { echo "::error::$*" >&2; exit 1; }

pinned=$(sed -nE 's/^image: rancher\/k3s:(v[0-9]+\.[0-9]+\.[0-9]+)-(k3s[0-9]+)@sha256:[0-9a-f]{64}$/\1+\2/p' "$config")
[[ $pinned =~ ^(v[0-9]+\.[0-9]+)\.[0-9]+\+k3s[0-9]+$ ]] || fail "não achei uma única imagem rancher/k3s com tag e digest em $config"
minor="${BASH_REMATCH[1]}"

body=$(curl -fsS --retry 3 --max-time 30 "$channels") || fail "a consulta a $channels falhou; não dá para dizer se o K3s $pinned está em dia"
latest=$(jq -er --arg minor "$minor" '.data[] | select(.id == $minor) | .latest' <<<"$body") ||
  fail "a resposta de $channels não traz o canal $minor; não dá para dizer se o K3s $pinned está em dia"
latest="${latest%$'\r'}"
[[ $latest =~ ^(v[0-9]+\.[0-9]+)\.[0-9]+\+k3s[0-9]+$ && ${BASH_REMATCH[1]} = "$minor" ]] ||
  fail "o canal $minor de $channels não traz uma versão $minor.x+k3sN; não dá para dizer se o K3s $pinned está em dia"

current=$(jq -r '.data[] | select(.id == "latest") | .latest' <<<"$body")
current="${current%$'\r'}"
major="${minor%.*}"
[[ $current =~ ^(v[0-9]+)\.([0-9]+)\.[0-9]+\+k3s[0-9]+$ && ${BASH_REMATCH[1]} = "$major" ]] ||
  fail "o canal latest de $channels não traz uma versão $major.x.y+k3sN; não dá para dizer se o minor $minor ainda tem suporte"
behind=$((BASH_REMATCH[2] - ${minor#*.}))

newest=$(printf '%s\n%s\n' "$pinned" "$latest" | sort -V | tail -n 1)
if [ "$behind" -ge 3 ]; then
  echo "::warning file=cluster/k3d.yaml::o K3s já está no $major.$((${minor#*.} + behind)) e cluster/k3d.yaml usa o $minor, $behind minors atrás, no fim do suporte ou já fora dele; confira a data em https://kubernetes.io/releases/ e troque de minor"
fi
if [ "$newest" != "$pinned" ]; then
  echo "::warning file=cluster/k3d.yaml::K3s $latest saiu no canal $minor e cluster/k3d.yaml usa $pinned; leia https://github.com/k3s-io/k3s/releases e troque a tag e o digest"
elif [ "$behind" -lt 3 ]; then
  echo "K3s em dia no canal $minor: cluster/k3d.yaml usa $pinned, o canal está em $latest"
fi
