mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}

run "image_policy_repository_accepts_owner_slash_name" {
  command = plan

  variables {
    image_policy_repository = "some-owner/repo.name_1"
  }
}

run "image_policy_repository_rejects_name_without_owner" {
  command = plan

  variables {
    image_policy_repository = "homelab-k8s"
  }

  expect_failures = [var.image_policy_repository]
}

run "image_policy_repository_rejects_extra_path_segment" {
  command = plan

  variables {
    image_policy_repository = "owner/name/extra"
  }

  expect_failures = [var.image_policy_repository]
}

run "argocd_repo_url_accepts_https_git_url" {
  command = plan

  variables {
    argocd_repo_url = "https://git.example.com/group/repo.git"
  }
}

run "argocd_repo_url_rejects_plain_http" {
  command = plan

  variables {
    argocd_repo_url = "http://github.com/owner/repo.git"
  }

  expect_failures = [var.argocd_repo_url]
}

run "argocd_repo_url_rejects_missing_git_suffix" {
  command = plan

  variables {
    argocd_repo_url = "https://github.com/owner/repo"
  }

  expect_failures = [var.argocd_repo_url]
}

run "node_cidr_accepts_ipv4_cidr" {
  command = plan

  variables {
    node_cidr = "10.10.0.0/16"
  }
}

run "node_cidr_rejects_address_without_prefix" {
  command = plan

  variables {
    node_cidr = "172.20.0.0"
  }

  expect_failures = [var.node_cidr]
}

run "node_cidr_rejects_ipv6" {
  command = plan

  variables {
    node_cidr = "fd00::/8"
  }

  expect_failures = [var.node_cidr]
}
