# ============================================================
# Azure Entra ID — SSO + RBAC
# ============================================================

data "azurerm_client_config" "current" {}

# ------------------------------------------------------------
# Security Groups
# ------------------------------------------------------------

resource "azuread_group" "aks_admins" {
  display_name     = "aks-admins"
  mail_nickname    = "aks-admins"
  security_enabled = true
  # Always include the runner MSI so Terraform can manage Kubernetes resources
  members = concat(
    [data.azurerm_client_config.current.object_id],
    var.admin_object_ids
  )
}

resource "azuread_group" "aks_developers" {
  display_name     = "aks-developers"
  mail_nickname    = "aks-developers"
  security_enabled = true
}

resource "azuread_group" "aks_viewers" {
  display_name     = "aks-viewers"
  mail_nickname    = "aks-viewers"
  security_enabled = true
}

# ------------------------------------------------------------
# App Registration: Teleport OIDC
# ------------------------------------------------------------

resource "azuread_application" "teleport" {
  display_name            = "teleport"
  group_membership_claims = ["SecurityGroup"]

  web {
    redirect_uris = ["https://${var.teleport_hostname}/v1/webapi/oidc/callback"]
    implicit_grant {
      id_token_issuance_enabled = true
    }
  }

  optional_claims {
    id_token {
      name = "groups"
    }
    access_token {
      name = "groups"
    }
  }

  required_resource_access {
    resource_app_id = "00000003-0000-0000-c000-000000000000" # Microsoft Graph
    resource_access {
      id   = "e1fe6dd8-ba31-4d61-89e7-88639da4683d" # User.Read (delegated)
      type = "Scope"
    }
  }
}

resource "azuread_service_principal" "teleport" {
  client_id                    = azuread_application.teleport.client_id
  app_role_assignment_required = false
}

resource "azuread_application_password" "teleport" {
  display_name          = "teleport-client-secret"
  application_object_id = azuread_application.teleport.object_id
}

# ------------------------------------------------------------
# App Registration: ArgoCD OIDC
# ------------------------------------------------------------

resource "azuread_application" "argocd" {
  display_name            = "argocd"
  group_membership_claims = ["SecurityGroup"]

  web {
    redirect_uris = ["https://${var.argocd_hostname}/auth/callback"]
  }

  optional_claims {
    id_token {
      name = "groups"
    }
    access_token {
      name = "groups"
    }
  }

  required_resource_access {
    resource_app_id = "00000003-0000-0000-c000-000000000000" # Microsoft Graph
    resource_access {
      id   = "e1fe6dd8-ba31-4d61-89e7-88639da4683d" # User.Read (delegated)
      type = "Scope"
    }
  }
}

resource "azuread_service_principal" "argocd" {
  client_id                    = azuread_application.argocd.client_id
  app_role_assignment_required = false
}

resource "azuread_application_password" "argocd" {
  display_name          = "argocd-client-secret"
  application_object_id = azuread_application.argocd.object_id
}

# ------------------------------------------------------------
# App Registration: Spinnaker OIDC
# ------------------------------------------------------------

resource "azuread_application" "spinnaker" {
  count                   = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0
  display_name            = "spinnaker"
  group_membership_claims = ["SecurityGroup"]

  web {
    redirect_uris = [
      "https://${var.spinnaker_hostname}/gate/login/oauth2/code/azure",
      "https://${var.spinnaker_hostname}/",
    ]
  }

  optional_claims {
    id_token {
      name = "groups"
    }
    access_token {
      name = "groups"
    }
  }

  required_resource_access {
    resource_app_id = "00000003-0000-0000-c000-000000000000" # Microsoft Graph
    resource_access {
      id   = "e1fe6dd8-ba31-4d61-89e7-88639da4683d" # User.Read (delegated)
      type = "Scope"
    }
  }
}

resource "azuread_service_principal" "spinnaker" {
  count                        = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0
  client_id                    = azuread_application.spinnaker[0].client_id
  app_role_assignment_required = false
}

resource "azuread_application_password" "spinnaker" {
  count                 = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0
  display_name          = "spinnaker-client-secret"
  application_object_id = azuread_application.spinnaker[0].object_id
}

# ------------------------------------------------------------
# Kubernetes RBAC — ClusterRoles + Bindings
# ------------------------------------------------------------

resource "kubernetes_cluster_role" "developer" {
  count = var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name = "developer"
  }

  rule {
    api_groups = ["", "apps", "batch", "autoscaling"]
    resources  = ["pods", "deployments", "services", "configmaps", "jobs", "cronjobs", "replicasets", "horizontalpodautoscalers"]
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
  }

  rule {
    api_groups = [""]
    resources  = ["pods/log", "pods/portforward"]
    verbs      = ["get", "list", "watch", "create"]
  }

  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "kubernetes_cluster_role_binding" "admins" {
  count = var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name = "entra-admins"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin"
  }
  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = azuread_group.aks_admins.object_id
  }
  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "kubernetes_cluster_role_binding" "developers" {
  count = var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name = "entra-developers"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "developer"
  }
  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = azuread_group.aks_developers.object_id
  }
  depends_on = [kubernetes_cluster_role.developer[0]]
}

resource "kubernetes_cluster_role_binding" "viewers" {
  count = var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name = "entra-viewers"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "view"
  }
  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = azuread_group.aks_viewers.object_id
  }
  depends_on = [azurerm_kubernetes_cluster.aks]
}
