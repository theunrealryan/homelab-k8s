#!/usr/bin/env bash
set -euo pipefail

usage="uso: prod-sync.sh <sha> [contexto] [--dry-run | --terminate=<início da operação em curso>] [--prune] [--unmerged]"
dry_only=0
prune=false
unmerged=0
terminate=""
args=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_only=1 ;;
    --prune) prune=true ;;
    --unmerged) unmerged=1 ;;
    --terminate=?*) terminate="${arg#*=}" ;;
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
if [ "$dry_only" = 1 ] && [ -n "$terminate" ]; then
  echo "$usage; --terminate encerra uma operação de verdade e não combina com --dry-run" >&2
  exit 2
fi
root=$(cd "$(dirname "$0")/.." && pwd)
if [ "$unmerged" = 1 ]; then
  echo "aviso: --unmerged aceita um commit fora da main, sem os checks e a revisão do merge"
else
  timeout 20 git -C "$root" fetch --quiet origin +refs/heads/main:refs/remotes/origin/main ||
    echo "aviso: o git fetch falhou ou passou de 20 s; a conferência usa a origin/main que já está neste clone" >&2
  merged=$(git -C "$root" rev-list --first-parent refs/remotes/origin/main) || merged=""
  if ! grep -qx "$sha" <<<"$merged"; then
    echo "recusado: não achei $sha entre os merges da origin/main deste clone; use o SHA do merge, e não o de um commit do PR (para sincronizar assim mesmo, --unmerged)" >&2
    exit 1
  fi
fi
terminate_limit="${TERMINATE_LIMIT_S:-120}"
dry_limit="${DRY_RUN_LIMIT_S:-180}"
sync_limit="${SYNC_LIMIT_S:-900}"
poll="${POLL_S:-3}"
pending=0
look="kubectl get application tasks-prod -n argocd --context $ctx -o jsonpath='{.status.operationState.phase} {.status.operationState.message}{\"\\n\"}'"

die() {
  echo "$*" >&2
  exit 1
}
on_exit() {
  if [ "$pending" = asked ]; then
    echo "o script saiu durante o pedido, e o Argo CD pode ter recebido a operação; confira antes de repetir: $look" >&2
  elif [ "$pending" = 1 ]; then
    echo "o script saiu antes do resultado, e a operação pedida continua no Argo CD; para olhar: $look" >&2
  fi
}
trap on_exit EXIT
jq() { command jq -b "$@"; }
read_app() { app=$(kubectl get application tasks-prod -n argocd --context "$ctx" -o json); }
field() { jq -r "$1 // \"\"" <<<"$app"; }
patch_app() { kubectl patch application tasks-prod -n argocd --context "$ctx" --type json -p "$1"; }

describe_operation() {
  jq -r '.status.operationState | "operação em curso: rev=\(.operation.sync.revision) dryRun=\(.operation.sync.dryRun // false) por \(.operation.initiatedBy.username // "?"), início \(.startedAt), há \(now - (.startedAt | fromdate) | floor) s\nfase \(.phase): \(.message // "sem mensagem")"' <<<"$app"
}

terminate_operation() {
  local start=$SECONDS
  if [ "$(field .status.operationState.phase)" = Running ]; then
    patch_app '[{"op":"test","path":"/status/operationState/startedAt","value":"'"$terminate"'"},{"op":"test","path":"/status/operationState/phase","value":"Running"},{"op":"replace","path":"/status/operationState/phase","value":"Terminating"}]' >/dev/null ||
      die "a operação não foi encerrada: ela mudou ou o patch falhou; rode de novo"
  fi
  while :; do
    if read_app; then
      case "$(field .status.operationState.phase)" in
        Running | Terminating) ;;
        *) break ;;
      esac
    fi
    [ $((SECONDS - start)) -lt "$terminate_limit" ] ||
      die "a operação não terminou em $terminate_limit s; veja os logs do argocd-application-controller"
    sleep "$poll"
  done
  echo "operação encerrada em $((SECONDS - start)) s: $(field .status.operationState.phase), $(field .status.operationState.message)"
}

warn_stuck_postgres() {
  local update pod deleting
  update=$(kubectl get statefulset postgres -n tasks-prod --context "$ctx" -o json | jq -r 'select(.status.observedGeneration == .metadata.generation) | .status.updateRevision') || return 0
  pod=$(kubectl get pod postgres-0 -n tasks-prod --context "$ctx" -o json 2>/dev/null |
    jq -r --arg update "$update" 'select($update != "" and .metadata.deletionTimestamp == null and .metadata.labels["controller-revision-hash"] != $update and any(.status.conditions[]?; .type == "Ready" and .status != "True")) | .metadata.uid') || return 0
  if [ -z "$pod" ]; then
    stuck=0
    return 0
  fi
  stuck=$((stuck + 1))
  if [ "$stuck" -lt 3 ] || [ "$warned" = 1 ]; then return 0; fi
  deleting=$(kubectl get pvc data-postgres-0 -n tasks-prod --context "$ctx" -o json | jq -r '.metadata.deletionTimestamp // ""') || return 0
  warned=1
  if [ -n "$deleting" ]; then
    echo "não apague o postgres-0: o PVC data-postgres-0 está marcado para remoção desde $deleting e só existe enquanto esse pod o usa; veja docs/runbooks/backup.md"
    return 0
  fi
  echo "o postgres-0 quebrado ainda é da revisão que falhou, e o StatefulSet não o troca sozinho; em outro terminal, rode:"
  echo "  kubectl delete pod postgres-0 -n tasks-prod --context $ctx"
}

run_sync() {
  local dry="$1" limit="$2" with_prune="$3" id phase start=$SECONDS
  id="prod-sync-$(date +%s)-$$-$dry"
  stuck=0
  warned=0
  pending=asked
  patch_app "$(jq -cn --arg sha "$sha" --arg id "$id" --argjson dry "$dry" --argjson prune "$with_prune" \
    '[{op: "add", path: "/operation", value: {initiatedBy: {username: "admin"}, info: [{name: "id", value: $id}], sync: ({revision: $sha, syncOptions: ["ServerSideApply=true"]} + if $prune then {prune: true} else {} end + if $dry then {dryRun: true} else {} end)}}]')" >/dev/null || {
    pending=0
    die "o kubectl não confirmou o pedido; confira antes de repetir: $look"
  }
  pending=1
  while :; do
    if read_app; then
      phase=$(field .status.operationState.phase)
      if [ "$(field '.status.operationState.operation.info[0].value')" = "$id" ]; then
        case "$phase" in
          Succeeded | Failed | Error) break ;;
        esac
        [ "$dry" = true ] || warn_stuck_postgres
      elif [ "$phase" = Running ] || [ "$phase" = Terminating ]; then
        pending=0
        describe_operation >&2
        die "outra operação começou antes, e o Argo CD vai descartar este pedido"
      fi
    fi
    [ $((SECONDS - start)) -lt "$limit" ] || die "sem resultado em $limit s"
    sleep "$poll"
  done
  pending=0
  echo "$phase rev=$(field .status.operationState.syncResult.revision) dryRun=$(field .status.operationState.operation.sync.dryRun) em $((SECONDS - start)) s: $(field .status.operationState.message)"
  if [ "$phase" != Succeeded ] || [ "$(field .status.operationState.syncResult.revision)" != "$sha" ]; then
    die "a operação não terminou como pedido"
  fi
}

read_app || die "não consegui ler o Application tasks-prod no contexto $ctx"
running=""
case "$(field .status.operationState.phase)" in
  Running | Terminating)
    running=$(field .status.operationState.startedAt)
    describe_operation
    ;;
esac
if [ "$terminate" != "$running" ]; then
  [ -n "$running" ] || die "recusado: não há operação em curso para encerrar; rode de novo sem --terminate"
  die "recusado: com uma operação em curso, o Argo CD ignora o pedido novo e o apaga no fim; espere ou, para encerrar essa operação, use --terminate=$running"
fi
if [ -n "$running" ]; then terminate_operation; fi
[ -z "$(field .operation)" ] ||
  die "recusado: há um pedido em .operation que o Argo CD ainda não começou; confira o argocd-application-controller"

echo "== dry-run de $sha"
run_sync true "$dry_limit" true
pruned=$(jq -r '.status.operationState.syncResult.resources[]? | select(.status == "Pruned") | "  \(.kind)/\(.name)"' <<<"$app")
echo "o prune remove: ${pruned:+$'\n'}${pruned:-nada}"
[ "$dry_only" = 0 ] || exit 0
if [ -n "$pruned" ] && [ "$prune" = false ]; then
  die "parado antes do sync: confira a lista e, se for isso mesmo, rode de novo com --prune"
fi

echo "== sync de $sha"
run_sync false "$sync_limit" "$prune"
