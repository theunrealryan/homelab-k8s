mock_provider "kubernetes" {
  override_during = plan

  mock_resource "kubernetes_secret_v1" {
    defaults = {
      data = { unset = "x" }
    }
  }
}
mock_provider "helm" {}
mock_provider "random" {}

override_data {
  target          = data.kubernetes_nodes.all
  override_during = plan
  values = {
    nodes = [
      { status = [{ addresses = [{ type = "InternalIP", address = "172.20.0.2" }] }] },
    ]
  }
}

run "secrets_carry_no_plain_data" {
  command = plan

  assert {
    condition = alltrue(concat(
      [for s in values(kubernetes_secret_v1.postgres) : nonsensitive(s.data) == tomap({ unset = "x" })],
      [for s in values(kubernetes_secret_v1.postgres_api) : nonsensitive(s.data) == tomap({ unset = "x" })],
      [for s in values(kubernetes_secret_v1.postgres_backup) : nonsensitive(s.data) == tomap({ unset = "x" })],
      [
        nonsensitive(kubernetes_secret_v1.grafana_admin.data) == tomap({ unset = "x" }),
        nonsensitive(kubernetes_secret_v1.argocd_admin.data) == tomap({ unset = "x" }),
        nonsensitive(kubernetes_secret_v1.argocd_secret.data) == tomap({ unset = "x" }),
      ],
    ))
    error_message = "A Secret managed by Terraform sets data. Passwords must only go through data_wo, otherwise they land in state and plan output (ADR 0007)."
  }
}

run "platform_namespaces_deny_all_ingress_by_default" {
  command = plan

  assert {
    condition = toset(keys(kubernetes_network_policy_v1.platform_default_deny)) == toset([
      "argocd", "cert-manager", "cosign-system", "monitoring",
    ])
    error_message = "A platform namespace lost (or gained without review) its default-deny ingress policy."
  }

  assert {
    condition = toset([
      for p in values(kubernetes_network_policy_v1.platform_default_deny) : p.metadata[0].namespace
      ]) == toset([
      kubernetes_namespace_v1.argocd.metadata[0].name,
      kubernetes_namespace_v1.cert_manager.metadata[0].name,
      kubernetes_namespace_v1.cosign_system.metadata[0].name,
      kubernetes_namespace_v1.monitoring.metadata[0].name,
    ])
    error_message = "default-deny does not target the argocd, cert-manager, cosign-system and monitoring namespaces."
  }

  assert {
    condition = alltrue([
      for p in values(kubernetes_network_policy_v1.platform_default_deny) :
      length(p.spec[0].ingress) == 0
      && p.spec[0].policy_types == tolist(["Ingress"])
      && p.spec[0].pod_selector[0].match_labels == null
    ])
    error_message = "default-deny must select every pod, list only Ingress and have no ingress rule; anything else opens the namespace."
  }
}

run "admission_webhook_fails_closed_and_stays_available" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.policy_controller.values[0]).webhook.configData["no-match-policy"] == "deny"
    error_message = "no-match-policy must be deny: with allow, an image with no matching ClusterImagePolicy is admitted in prod (ADR 0010)."
  }

  assert {
    condition     = try(yamldecode(helm_release.policy_controller.values[0]).webhook.failurePolicy, "Fail") == "Fail"
    error_message = "webhook.failurePolicy must stay Fail: Ignore admits unsigned images whenever the webhook is down (ADR 0010)."
  }

  assert {
    condition     = yamldecode(helm_release.policy_controller.values[0]).webhook.replicaCount >= 2
    error_message = "The webhook needs at least 2 replicas: with failurePolicy Fail and one replica, a node drain blocks every new prod pod (ADR 0010)."
  }

  assert {
    condition     = try(yamldecode(helm_release.policy_controller.values[0]).webhook.extraArgs["disable-tuf"], false) == true
    error_message = "webhook.extraArgs.disable-tuf must be true: without it the webhook panics at startup when the TUF mirror is unreachable, and failurePolicy Fail then rejects every status update in prod (ADR 0010)."
  }
}

run "platform_namespaces_enforce_restricted_pod_security" {
  command = plan

  assert {
    condition = alltrue([
      for ns in [
        kubernetes_namespace_v1.argocd,
        kubernetes_namespace_v1.cert_manager,
        kubernetes_namespace_v1.cosign_system,
        kubernetes_namespace_v1.monitoring,
      ] : ns.metadata[0].labels["pod-security.kubernetes.io/enforce"] == "restricted"
    ])
    error_message = "argocd, cert-manager, cosign-system and monitoring must enforce the restricted Pod Security level; only node-exporter needs privileged."
  }
}

run "argocd_and_cert_manager_request_memory" {
  command = plan

  assert {
    condition = alltrue([
      for request in [
        try(yamldecode(helm_release.argocd.values[0]).controller.resources.requests.memory, null),
        try(yamldecode(helm_release.argocd.values[0]).repoServer.resources.requests.memory, null),
        try(yamldecode(helm_release.argocd.values[0]).server.resources.requests.memory, null),
        try(yamldecode(helm_release.argocd.values[0]).redis.resources.requests.memory, null),
        try(yamldecode(helm_release.cert_manager.values[0]).resources.requests.memory, null),
        try(yamldecode(helm_release.cert_manager.values[0]).webhook.resources.requests.memory, null),
        try(yamldecode(helm_release.cert_manager.values[0]).cainjector.resources.requests.memory, null),
      ] : request != null
    ])
    error_message = "An Argo CD or cert-manager container lost its memory request: without it the scheduler reserves nothing for the pod and node-pressure eviction ranks any usage as above request."
  }
}

run "only_repo_server_and_policy_controller_reach_the_internet" {
  command = plan

  assert {
    condition = {
      for p in values(kubernetes_network_policy_v1.platform_internet_egress) :
      p.metadata[0].namespace => p.spec[0].pod_selector[0].match_labels
      } == {
      argocd        = tomap({ "app.kubernetes.io/name" = "argocd-repo-server" })
      cosign-system = tomap({ "app.kubernetes.io/name" = "policy-controller" })
    }
    error_message = "Only the Argo CD repo-server and the policy-controller webhook may reach the internet; an empty or wider selector opens the whole namespace."
  }

  assert {
    condition = alltrue([
      for p in values(kubernetes_network_policy_v1.platform_internet_egress) :
      [for r in p.spec[0].egress : {
        cidrs  = [for t in r.to : t.ip_block[0].cidr]
        except = [for t in r.to : toset(t.ip_block[0].except)]
        ports  = [for port in r.ports : "${port.protocol}/${port.port}"]
        }] == [{
        cidrs  = ["0.0.0.0/0"]
        except = [toset(["10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"])]
        ports  = ["TCP/443"]
      }]
    ])
    error_message = "Internet egress must stay on TCP 443 and exclude the private, CGNAT and link-local ranges."
  }

  assert {
    condition     = length(regexall("(?m)^resource ", file("${path.module}/platform-internet-egress.tf"))) == 1
    error_message = "platform-internet-egress.tf is exempt from the Trivy check for 0.0.0.0/0 egress, so it must hold a single NetworkPolicy resource, the one asserted here."
  }
}

run "probe_mounts_only_the_public_ca_and_reaches_only_traefik" {
  command = plan

  assert {
    condition = [
      for v in kubernetes_deployment_v1.blackbox_exporter.spec[0].template[0].spec[0].volume :
      [for i in v.secret[0].items : i.key] if length(v.secret) > 0
    ] == [["ca.crt"]]
    error_message = "The probe must mount only ca.crt: the same Secret holds the private key of the certificate that cert-manager issued to carry the CA."
  }

  assert {
    condition = [
      for r in kubernetes_network_policy_v1.probe_egress_traefik.spec[0].egress : {
        pods       = [for t in r.to : t.pod_selector[0].match_labels]
        namespaces = [for t in r.to : t.namespace_selector[0].match_labels]
        ports      = [for p in r.ports : "${p.protocol}/${p.port}"]
      }
      ] == [{
        pods       = [tomap({ "app.kubernetes.io/name" = "traefik" })]
        namespaces = [tomap({ "kubernetes.io/metadata.name" = "kube-system" })]
        ports      = ["TCP/8443"]
    }]
    error_message = "The probe may leave the namespace only for the websecure port of Traefik."
  }
}

run "traefik_leaves_a_dead_node_early_and_keeps_the_k3s_tolerations" {
  command = plan

  assert {
    condition = alltrue([
      for key in ["node.kubernetes.io/not-ready", "node.kubernetes.io/unreachable"] :
      anytrue([
        for t in yamldecode(kubernetes_manifest.traefik_config.manifest.spec.valuesContent).tolerations :
        t.key == key && t.effect == "NoExecute" && try(t.tolerationSeconds, 300) <= 60
      ])
    ])
    error_message = "Traefik has a single replica: without a short tolerationSeconds it stays on a dead node for the default 300 s and nothing answers."
  }

  assert {
    condition = alltrue([
      for key in ["CriticalAddonsOnly", "node-role.kubernetes.io/control-plane"] :
      contains([for t in yamldecode(kubernetes_manifest.traefik_config.manifest.spec.valuesContent).tolerations : t.key], key)
    ])
    error_message = "Helm replaces lists, so the tolerations that K3s sets for Traefik must be repeated here."
  }

  assert {
    condition = contains(
      yamldecode(kubernetes_manifest.traefik_config.manifest.spec.valuesContent).additionalArguments,
      "--serversTransport.forwardingTimeouts.dialTimeout=1s",
    )
    error_message = "Without a short dial timeout, a request sent to the pod of a dead node hangs past the 5 s of the clients."
  }

  assert {
    condition = alltrue([
      for flag in ["--accesslog=true", "--accesslog.filters.statuscodes=429,499,500-599", "--accesslog.filters.minduration=300ms"] :
      contains(yamldecode(kubernetes_manifest.traefik_config.manifest.spec.valuesContent).additionalArguments, flag)
    ])
    error_message = "Traefik must log the 429, 499, 5xx and 300 ms or slower answers: they are what the SLOs count, and the metrics do not say which request it was."
  }
}

run "argocd_chart_creates_no_cluster_roles" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.argocd.values[0]).createClusterRoles == false
    error_message = "createClusterRoles must be false: with true, the default of the chart, the controller gets every verb on every resource of the cluster (ADR 0008)."
  }
}

run "argocd_roles_never_delete_pvcs_or_touch_secrets" {
  command = plan

  assert {
    condition = alltrue([
      for role in [kubernetes_role_v1.argocd_controller, kubernetes_role_v1.argocd_server] :
      !anytrue([
        for r in role.rule :
        contains(r.resources, "persistentvolumeclaims") && contains(r.verbs, "delete")
      ])
    ])
    error_message = "No Argo CD Role may delete PVCs: a prune would take the Postgres and backup volumes with it (ADR 0008)."
  }

  assert {
    condition     = !contains(keys(yamldecode(helm_release.argocd_apps.values[0]).applications["tasks-prod"].syncPolicy), "automated")
    error_message = "tasks-prod must sync by hand: with automated sync a merge reaches prod without the SLO gate or the preflight (ADR 0008)."
  }

  assert {
    condition     = strcontains(file("${path.module}/charts/homelab-ca/templates/issuers.yaml"), "  nameConstraints:\n    critical: true\n    permitted:\n      dnsDomains:\n        - localhost\n      ipRanges:\n        - 127.0.0.0/8\n        - ::1/128\n  issuerRef:")
    error_message = "The local CA goes into the system trust store, so it may only sign for localhost and loopback."
  }

  assert {
    condition = alltrue([
      for role in [kubernetes_role_v1.argocd_controller, kubernetes_role_v1.argocd_server] :
      !anytrue([
        for r in role.rule :
        anytrue([for res in r.resources : contains(["secrets", "serviceaccounts", "roles", "rolebindings", "*"], res)])
        || contains(r.verbs, "*")
      ])
    ])
    error_message = "Argo CD Roles must not cover secrets, serviceaccounts, RBAC or wildcards (ADR 0008)."
  }

  assert {
    condition = !anytrue([
      for r in kubernetes_role_v1.argocd_controller.rule :
      anytrue([for res in r.resources : contains(["pods", "jobs", "replicasets", "controllerrevisions", "endpoints", "endpointslices", "certificaterequests"], res)])
      && anytrue([for v in r.verbs : contains(["create", "update", "patch", "delete"], v)])
    ])
    error_message = "The Argo CD controller may only read the child resources it observes (ADR 0008)."
  }

  assert {
    condition = alltrue([
      for role in [kubernetes_role_v1.argocd_controller, kubernetes_role_v1.argocd_server] :
      role.metadata[0].namespace == "tasks-prod"
    ])
    error_message = "Argo CD Roles must live only in tasks-prod."
  }
}

run "node_ip_inside_node_cidr_is_accepted" {
  command = plan
}

run "node_ip_outside_node_cidr_blocks_platform_egress" {
  command = plan

  override_data {
    target          = data.kubernetes_nodes.all
    override_during = plan
    values = {
      nodes = [
        { status = [{ addresses = [{ type = "InternalIP", address = "10.9.9.9" }] }] },
      ]
    }
  }

  expect_failures = [kubernetes_network_policy_v1.platform_egress]
}
