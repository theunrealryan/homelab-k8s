#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

kubeconfig="${1:?uso: netpol-check.sh <kubeconfig>}"
if command -v cygpath >/dev/null 2>&1; then kubeconfig=$(cygpath -m "$kubeconfig"); fi
image="${NETPOL_PROBE_IMAGE:-busybox:1.37@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028}"
[[ "$image" == *@sha256:* ]] || { echo "NETPOL_PROBE_IMAGE precisa de digest" >&2; exit 1; }
overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":1000,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"@NAME@","image":"@IMAGE@","command":["sh","-c","nc -z -w 3 @TARGET@ 5432 && echo REACHED || echo BLOCKED"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
kc() { kubectl --kubeconfig "$kubeconfig" "$@"; }

probe() {
  local ns=$1 name=$2 out _
  shift 2
  for _ in $(seq 1 10); do
    kc -n "$ns" delete pod "$name" --ignore-not-found --wait >/dev/null 2>&1 || true
    if kc -n "$ns" run "$name" --restart=Never --image="$image" "$@" \
      --overrides="$(sed -e "s|@NAME@|$name|" -e "s|@IMAGE@|$image|" -e "s|@TARGET@|$target|" <<<"$overrides")" >/dev/null 2>&1 \
      && kc -n "$ns" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$name" --timeout=120s >/dev/null 2>&1; then
      out=$(kc -n "$ns" logs "$name" 2>/dev/null) || out=""
      kc -n "$ns" delete pod "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
      case "$out" in
        *REACHED*) echo REACHED; return 0 ;;
        *BLOCKED*) echo BLOCKED; return 0 ;;
      esac
    fi
    sleep 10
  done
  echo "sonda $name sem resultado" >&2
  return 1
}

target=$(kc -n tasks-dev get pod postgres-0 -o jsonpath='{.status.podIP}')
[ -n "$target" ] || { echo "postgres-0 sem IP" >&2; exit 1; }

denied=$(probe default np-denied)
[ "$denied" = BLOCKED ] || { echo "networkpolicy falhou: pod fora do tasks-dev alcançou postgres:5432" >&2; exit 1; }
echo "bloqueado como esperado: default -> $target:5432"

allowed=$(probe tasks-dev np-allowed --labels=app.kubernetes.io/name=tasks-api)
[ "$allowed" = REACHED ] || { echo "networkpolicy falhou: pod com label tasks-api não alcançou postgres:5432" >&2; exit 1; }
echo "permitido como esperado: tasks-dev com label tasks-api -> postgres:5432"
