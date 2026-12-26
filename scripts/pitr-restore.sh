#!/usr/bin/env bash
set -euo pipefail

usage="uso: [SYSID=<identificador>] [ALLOW_GAP=1] [CLOCK_MARGIN_S=<segundos>] pitr-restore.sh <namespace> <instante com fuso, como o now() do banco | latest> [contexto]"
ns="${1:?$usage}"
instant="${2:?$usage}"
ctx="${3:-k3d-homelab}"
pod=postgres-pitr

if [ "$instant" != latest ] && ! [[ $instant =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[\ T][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)$ ]]; then
  echo "instante inválido: '$instant'. Use o formato do now() do banco, com fuso, por exemplo '2026-12-21 22:30:00.123456+00', ou latest" >&2
  exit 2
fi

if [ -n "${DUMP:-}" ] && [ -e "$DUMP" ]; then
  echo "$DUMP já existe e pode ser de outra recuperação; escolha outro nome" >&2
  exit 1
fi

margin=${CLOCK_MARGIN_S:-300}
[[ $margin =~ ^[0-9]+$ ]] || { echo "CLOCK_MARGIN_S inválido: '$margin'. Use um número de segundos" >&2; exit 2; }

allow_gap=0
[ "${ALLOW_GAP:-}" != 1 ] || allow_gap=1

k() {
  local sub="$1"
  shift
  kubectl "$sub" --context "$ctx" -n "$ns" "$@"
}

containers=$(k get statefulset postgres -o jsonpath='{.spec.template.spec.containers[*].name}')
case " $containers " in
  *" wal-archiver "*) ;;
  *) echo "o StatefulSet postgres de $ns não arquiva WAL (componente wal-archive ausente)" >&2; exit 1 ;;
esac
if k get pod "$pod" -o name >/dev/null 2>&1; then
  echo "o pod $pod já existe em $ns; apague com: kubectl delete pod $pod -n $ns --context $ctx" >&2
  exit 1
fi

sysid=${SYSID:-}
if [ "$instant" = latest ]; then
  target=latest
  epoch=0
  if [ -z "$sysid" ]; then
    sysid=$(k exec postgres-0 -c postgres -- psql -U postgres -XAtq -c "select system_identifier from pg_control_system()")
  fi
elif [ -n "$sysid" ]; then
  IFS='|' read -r target epoch < <(k exec postgres-0 -c postgres -- psql -U postgres -XAtq -c \
    "select to_char(t at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00', extract(epoch from t)::bigint from (select '$instant'::timestamptz as t) s")
else
  IFS='|' read -r target epoch sysid < <(k exec postgres-0 -c postgres -- psql -U postgres -XAtq -c \
    "select to_char(t at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00', extract(epoch from t)::bigint, system_identifier from (select '$instant'::timestamptz as t) s, pg_control_system()")
fi
[[ $sysid =~ ^[0-9]+$ && $epoch =~ ^[0-9]+$ ]] || { echo "resposta inesperada do banco para o instante ou SYSID inválido" >&2; exit 1; }

image=$(k get statefulset postgres -o jsonpath='{.spec.template.spec.containers[?(@.name=="postgres")].image}')
scripts=$(k get statefulset postgres -o jsonpath='{.spec.template.spec.volumes[?(@.name=="wal-scripts")].configMap.name}')

cleanup() {
  [ -z "${DUMP:-}" ] || rm -f "$DUMP.partial"
  if [ "${KEEP:-}" = 1 ]; then
    echo "pod $pod mantido; apague com: kubectl delete pod $pod -n $ns --context $ctx" >&2
  else
    k delete pod "$pod" --now --ignore-not-found >/dev/null || true
  fi
}
trap cleanup EXIT

start=$(date +%s)
k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  labels:
    app.kubernetes.io/name: postgres-pitr
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 5
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: postgres
      image: $image
      command: ["sh", "/wal-scripts/recover.sh"]
      env:
        - name: SYSID
          value: "$sysid"
        - name: TARGET
          value: "$target"
        - name: TARGET_EPOCH
          value: "$epoch"
        - name: ALLOW_GAP
          value: "$allow_gap"
        - name: CLOCK_MARGIN_S
          value: "$margin"
        - name: PGHOST
          value: /tmp
        - name: PGUSER
          value: postgres
        - name: PGDATABASE
          value: tasks
      readinessProbe:
        exec:
          command: ["test", "-f", "/tmp/ready"]
        periodSeconds: 1
      resources:
        requests:
          cpu: 100m
          memory: 128Mi
        limits:
          cpu: 500m
          memory: 512Mi
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - name: wal-archive
          mountPath: /wal-archive
          readOnly: true
        - name: wal-scripts
          mountPath: /wal-scripts
          readOnly: true
        - name: restore
          mountPath: /restore
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: wal-archive
      persistentVolumeClaim:
        claimName: postgres-wal-archive
        readOnly: true
    - name: wal-scripts
      configMap:
        name: $scripts
    - name: restore
      emptyDir:
        sizeLimit: 2Gi
    - name: tmp
      emptyDir:
        sizeLimit: 64Mi
YAML

state=
for _ in $(seq 1 600); do
  state=$(k get pod "$pod" -o jsonpath='{.status.phase} {.status.conditions[?(@.type=="Ready")].status}')
  case "$state" in
    "Running True") break ;;
    Failed* | Succeeded*)
      logs=$(k logs "$pod" 2>&1 || true)
      printf '%s\n' "$logs" >&2
      if grep -q 'recovery ended before configured recovery target' <<<"$logs"; then
        echo "o arquivo não tem commit depois de $instant. No banco em uso, rode 'select pg_current_xact_id()' e 'select pg_switch_wal()', espere o arquivamento e repita" >&2
      fi
      exit 1
      ;;
  esac
  sleep 1
done
[ "$state" = "Running True" ] || { echo "recuperação não ficou pronta em 600 s" >&2; k logs "$pod" >&2 || true; exit 1; }
elapsed=$(($(date +%s) - start))

count=$(k exec "$pod" -- psql -XAtq -c 'select count(*) from tasks')
echo "base: $(k exec "$pod" -- sh -c 'cat /tmp/base')" >&2
echo "recuperado até o último commit em: $(k exec "$pod" -- sh -c 'cat /tmp/replayed')" >&2
echo "recuperação em ${elapsed} s" >&2
k exec "$pod" -- sh -c 'cat /tmp/warnings 2>/dev/null || true' >&2
echo "tarefas em $instant (arquivo $sysid): $count" >&2
if [ -n "${DUMP:-}" ]; then
  k exec "$pod" -- pg_dump -Fc >"$DUMP.partial"
  k exec -i "$pod" -- sh -c 'pg_restore -f - >/dev/null' <"$DUMP.partial" || {
    echo "não foi possível reler o dump inteiro, e ele foi descartado; confira o espaço em disco de $(dirname "$DUMP")" >&2
    exit 1
  }
  mv "$DUMP.partial" "$DUMP"
  echo "dump do banco recuperado em $DUMP" >&2
fi
echo "$count"
