def pod: (.spec.jobTemplate // .).spec.template.spec;
map(select(.kind | IN("Deployment", "StatefulSet", "DaemonSet", "CronJob", "Job"))) as $workloads
| ($workloads[] | select(.metadata.name == "tasks-api")) as $api
| (["tasks-api", "postgres", "postgres-backup"] - [$workloads[].metadata.name]) == []
  and all($workloads[] | pod; .automountServiceAccountToken == false and all((.containers + (.initContainers // []))[]; .image | test("@sha256:[0-9a-f]{64}$")))
  and any(.[]; .kind == "PodDisruptionBudget" and .spec.selector.matchLabels == $api.spec.selector.matchLabels and .spec.minAvailable == 1)
  and any(.[]; .kind == "HorizontalPodAutoscaler" and .spec.scaleTargetRef.name == "tasks-api" and .spec.minReplicas >= 2)
