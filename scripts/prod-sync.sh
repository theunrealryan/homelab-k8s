#!/usr/bin/env bash
set -euo pipefail

usage="uso: prod-sync.sh <sha> [contexto] [--dry-run] [--terminate]"
dry_only=0
terminate=0
args=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_only=1 ;;
    --terminate) terminate=1 ;;
    -*) echo "$usage" >&2; exit 2 ;;
    *) args+=("$arg") ;;
  esac
done
sha="${args[0]:-}"
ctx="${args[1]:-k3d-homelab}"
if ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || [ "${#args[@]}" -gt 2 ]; then
  echo "$usage; <sha> é o SHA completo de um commit (git rev-parse)" >&2
  exit 2
fi
terminate_limit="${TERMINATE_LIMIT_S:-120}"
dry_limit="${DRY_RUN_LIMIT_S:-180}"
sync_limit="${SYNC_LIMIT_S:-900}"
poll="${POLL_S:-3}"

die() {
  echo "$*" >&2
  exit 1
}
jq() { command jq -b "$@"; }
read_app() {
  app=$(kubectl get application tasks-prod -n argocd --context "$ctx" -o json) ||
    die "não consegui ler o Application tasks-prod no contexto $ctx"
}
field() { jq -r "$1 // \"\"" <<<"$app"; }
patch_app() { kubectl patch application tasks-prod -n argocd --context "$ctx" --type json -p "$1"; }

describe_operation() {
  jq -r '.status.operationState | "operação em curso: rev=\(.operation.sync.revision) dryRun=\(.operation.sync.dryRun // false) por \(.operation.initiatedBy.username // "?"), há \(now - (.startedAt | fromdate) | floor) s\nfase \(.phase): \(.message // "sem mensagem")"' <<<"$app"
}

terminate_operation() {
  local started start=$SECONDS
  started=$(field .status.operationState.startedAt)
  if [ "$(field .status.operationState.phase)" = Running ]; then
    patch_app '[{"op":"test","path":"/status/operationState/startedAt","value":"'"$started"'"},{"op":"test","path":"/status/operationState/phase","value":"Running"},{"op":"replace","path":"/status/operationState/phase","value":"Terminating"}]' >/dev/null ||
      die "a operação mudou enquanto era encerrada; rode de novo"
  fi
  while :; do
    read_app
    case "$(field .status.operationState.phase)" in
      Running | Terminating) ;;
      *) break ;;
    esac
    [ $((SECONDS - start)) -lt "$terminate_limit" ] ||
      die "a operação não terminou em $terminate_limit s; veja os logs do argocd-application-controller"
    sleep "$poll"
  done
  echo "operação encerrada em $((SECONDS - start)) s: $(field .status.operationState.phase), $(field .status.operationState.message)"
}

warn_stuck_postgres() {
  local update pod
  update=$(kubectl get statefulset postgres -n tasks-prod --context "$ctx" -o json | jq -r 'select(.status.observedGeneration == .metadata.generation) | .status.updateRevision') || return 0
  pod=$(kubectl get pod postgres-0 -n tasks-prod --context "$ctx" -o json 2>/dev/null |
    jq -r --arg update "$update" 'select($update != "" and .metadata.deletionTimestamp == null and .metadata.labels["controller-revision-hash"] != $update and any(.status.conditions[]?; .type == "Ready" and .status != "True")) | .metadata.uid') || return 0
  if [ -z "$pod" ]; then
    stuck=0
    return 0
  fi
  stuck=$((stuck + 1))
  if [ "$stuck" -eq 3 ]; then
    echo "o postgres-0 quebrado continua na revisão anterior do StatefulSet, e o Kubernetes não o troca sozinho; em outro terminal, rode:"
    echo "  kubectl delete pod postgres-0 -n tasks-prod --context $ctx"
  fi
}

run_sync() {
  local dry="$1" limit="$2" id start=$SECONDS
  id="prod-sync-$(date +%s)-$$-$dry"
  stuck=0
  patch_app "$(jq -cn --arg sha "$sha" --arg id "$id" --argjson dry "$dry" \
    '[{op: "add", path: "/operation", value: {initiatedBy: {username: "admin"}, info: [{name: "id", value: $id}], sync: ({revision: $sha, prune: true, syncOptions: ["ServerSideApply=true"]} + if $dry then {dryRun: true} else {} end)}}]')" >/dev/null
  while :; do
    read_app
    if [ "$(field '.status.operationState.operation.info[0].value')" = "$id" ]; then
      case "$(field .status.operationState.phase)" in
        Succeeded | Failed | Error) break ;;
      esac
      [ "$dry" = true ] || warn_stuck_postgres
    fi
    if [ $((SECONDS - start)) -ge "$limit" ]; then
      describe_operation >&2
      die "sem resultado em $limit s; a operação não foi encerrada"
    fi
    sleep "$poll"
  done
  echo "$(field .status.operationState.phase) rev=$(field .status.operationState.syncResult.revision) dryRun=$(field .status.operationState.operation.sync.dryRun) em $((SECONDS - start)) s: $(field .status.operationState.message)"
  [ "$(field .status.operationState.phase)" = Succeeded ] &&
    [ "$(field .status.operationState.syncResult.revision)" = "$sha" ] ||
    die "o sync não terminou como pedido"
}

read_app
case "$(field .status.operationState.phase)" in
  Running | Terminating)
    describe_operation
    [ "$terminate" = 1 ] ||
      die "recusado: com uma operação em curso, o Argo CD ignora o pedido novo e o apaga no fim; espere ou rode de novo com --terminate"
    terminate_operation
    ;;
esac
[ -z "$(field .operation)" ] ||
  die "recusado: há um pedido em .operation que o Argo CD ainda não começou; confira o argocd-application-controller"

echo "== dry-run de $sha"
run_sync true "$dry_limit"
pruned=$(jq -r '.status.operationState.syncResult.resources[]? | select(.status == "Pruned") | "  \(.kind)/\(.name)"' <<<"$app")
echo "o prune remove: ${pruned:+$'\n'}${pruned:-nada}"
[ "$dry_only" = 0 ] || exit 0

echo "== sync de $sha"
run_sync false "$sync_limit"
