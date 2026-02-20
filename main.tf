terraform {
  required_version = ">= 1.6.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.12"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.24"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 4.0"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 2.0"
    }
    kubectl = {
      source  = "gavinbunney/kubectl"
      version = "~> 1.14"
    }
    null = {
      source  = "hashicorp/null"
      version = "~> 3.0"
    }
  }

  backend "azurerm" {
    resource_group_name  = "rg-terraform-state"
    storage_account_name = "tfstatew27h0c4b"
    container_name       = "tfstate"
    key                  = "staging.terraform.tfstate"
    use_azuread_auth     = true
  }
}

provider "azurerm" {
  features {}
}

provider "cloudflare" {
  api_token = var.cloudflare_api_token
}

provider "azuread" {}

locals {
  # Use admin kubeconfig so Terraform bypasses Entra ID auth during apply
  kube_config = {
    host                   = azurerm_kubernetes_cluster.aks.kube_admin_config.0.host
    client_certificate     = base64decode(azurerm_kubernetes_cluster.aks.kube_admin_config.0.client_certificate)
    client_key             = base64decode(azurerm_kubernetes_cluster.aks.kube_admin_config.0.client_key)
    cluster_ca_certificate = base64decode(azurerm_kubernetes_cluster.aks.kube_admin_config.0.cluster_ca_certificate)
  }

  velero_storage_account_name     = "velero${substr(md5(data.azurerm_client_config.current.subscription_id), 0, 18)}"
  external_secrets_key_vault_name = "kv-${substr(md5(data.azurerm_client_config.current.subscription_id), 0, 8)}-addons"
  karpenter_subnet_id             = length(trimspace(var.karpenter_vnet_subnet_id)) > 0 ? var.karpenter_vnet_subnet_id : azurerm_subnet.karpenter.id
  teleport_lb_ip                  = try(data.kubernetes_service.teleport[0].status[0].load_balancer[0].ingress[0].ip, "")
}

provider "helm" {
  kubernetes {
    host                   = local.kube_config.host
    client_certificate     = local.kube_config.client_certificate
    client_key             = local.kube_config.client_key
    cluster_ca_certificate = local.kube_config.cluster_ca_certificate
  }
}

provider "kubernetes" {
  host                   = local.kube_config.host
  client_certificate     = local.kube_config.client_certificate
  client_key             = local.kube_config.client_key
  cluster_ca_certificate = local.kube_config.cluster_ca_certificate
}

provider "kubectl" {
  host                   = local.kube_config.host
  client_certificate     = local.kube_config.client_certificate
  client_key             = local.kube_config.client_key
  cluster_ca_certificate = local.kube_config.cluster_ca_certificate
  load_config_file       = false
}

# Reference resources created by bootstrap
data "azurerm_resource_group" "main" {
  name = var.resource_group_name
}

data "azurerm_subnet" "subnet1" {
  name                 = var.subnet1_name
  virtual_network_name = var.vnet_name
  resource_group_name  = var.resource_group_name
}

resource "azurerm_subnet" "karpenter" {
  name                 = var.karpenter_subnet_name
  resource_group_name  = var.resource_group_name
  virtual_network_name = var.vnet_name
  address_prefixes     = [var.karpenter_subnet_address_prefix]
}

resource "azurerm_kubernetes_cluster" "aks" {
  name                      = var.aks_cluster_name
  location                  = data.azurerm_resource_group.main.location
  resource_group_name       = data.azurerm_resource_group.main.name
  dns_prefix                = var.aks_dns_prefix
  kubernetes_version        = var.kubernetes_version
  private_cluster_enabled   = true
  private_dns_zone_id       = "System"
  oidc_issuer_enabled       = true
  workload_identity_enabled = true
  node_resource_group       = var.aks_node_resource_group
  tags                      = var.tags

  default_node_pool {
    name           = "default"
    node_count     = var.aks_node_count
    vm_size        = var.aks_vm_size
    vnet_subnet_id = data.azurerm_subnet.subnet1.id
    zones          = ["1"]
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [var.aks_identity_id]
  }

  network_profile {
    network_plugin = "azure"
    network_policy = "azure"
    service_cidr   = "10.1.0.0/16"
    dns_service_ip = "10.1.0.10"
  }

  azure_active_directory_role_based_access_control {
    managed                = true
    azure_rbac_enabled     = false # Use Kubernetes RBAC, not Azure RBAC
    admin_group_object_ids = [azuread_group.aks_admins.object_id]
  }
}

resource "azurerm_user_assigned_identity" "karpenter" {
  name                = "id-karpenter"
  location            = data.azurerm_resource_group.main.location
  resource_group_name = data.azurerm_resource_group.main.name
  tags                = var.tags
}

resource "azurerm_federated_identity_credential" "karpenter" {
  name                = "fic-karpenter"
  resource_group_name = data.azurerm_resource_group.main.name
  parent_id           = azurerm_user_assigned_identity.karpenter.id
  audience            = ["api://AzureADTokenExchange"]
  issuer              = azurerm_kubernetes_cluster.aks.oidc_issuer_url
  subject             = "system:serviceaccount:kube-system:karpenter-sa"

  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "azurerm_storage_account" "velero" {
  name                            = local.velero_storage_account_name
  resource_group_name             = data.azurerm_resource_group.main.name
  location                        = data.azurerm_resource_group.main.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  account_kind                    = "StorageV2"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = true
  tags                            = var.tags
}

resource "azurerm_storage_container" "velero" {
  name                  = var.velero_blob_container_name
  storage_account_name  = azurerm_storage_account.velero.name
  container_access_type = "private"
}

resource "azurerm_user_assigned_identity" "velero" {
  name                = "id-velero"
  location            = data.azurerm_resource_group.main.location
  resource_group_name = data.azurerm_resource_group.main.name
  tags                = var.tags
}

resource "azurerm_user_assigned_identity" "external_secrets" {
  name                = "id-external-secrets"
  location            = data.azurerm_resource_group.main.location
  resource_group_name = data.azurerm_resource_group.main.name
  tags                = var.tags
}

resource "azurerm_key_vault" "addons" {
  name                          = local.external_secrets_key_vault_name
  location                      = data.azurerm_resource_group.main.location
  resource_group_name           = data.azurerm_resource_group.main.name
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  sku_name                      = "standard"
  purge_protection_enabled      = false
  soft_delete_retention_days    = 7
  enable_rbac_authorization     = true
  public_network_access_enabled = true
  tags                          = var.tags
}

resource "azurerm_role_assignment" "external_secrets_key_vault_reader" {
  scope                = azurerm_key_vault.addons.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.external_secrets.principal_id
}

resource "azurerm_federated_identity_credential" "external_secrets" {
  name                = "fic-external-secrets"
  resource_group_name = data.azurerm_resource_group.main.name
  parent_id           = azurerm_user_assigned_identity.external_secrets.id
  audience            = ["api://AzureADTokenExchange"]
  issuer              = azurerm_kubernetes_cluster.aks.oidc_issuer_url
  subject             = "system:serviceaccount:external-secrets:external-secrets"

  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "azurerm_federated_identity_credential" "velero" {
  name                = "fic-velero"
  resource_group_name = data.azurerm_resource_group.main.name
  parent_id           = azurerm_user_assigned_identity.velero.id
  audience            = ["api://AzureADTokenExchange"]
  issuer              = azurerm_kubernetes_cluster.aks.oidc_issuer_url
  subject             = "system:serviceaccount:velero:velero"

  depends_on = [azurerm_kubernetes_cluster.aks]
}

# Public IP for NGINX ingress - in rg-network so runner can manage it without node RG access
resource "azurerm_public_ip" "nginx_ingress" {
  name                = "pip-nginx-ingress"
  location            = data.azurerm_resource_group.main.location
  resource_group_name = data.azurerm_resource_group.main.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

# NGINX Ingress Controller with public Azure Load Balancer
resource "helm_release" "nginx_ingress" {
  count            = 0 # migrated to ArgoCD Application
  name             = "nginx-ingress"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  namespace        = "ingress-nginx"
  create_namespace = true
  version          = "4.8.3"
  timeout          = 600

  depends_on = [azurerm_kubernetes_cluster.aks]

  values = [
    <<-EOT
    controller:
      service:
        type: LoadBalancer
        externalTrafficPolicy: Local
        annotations:
          service.beta.kubernetes.io/azure-pip-name: "pip-nginx-ingress"
          service.beta.kubernetes.io/azure-load-balancer-resource-group: "${data.azurerm_resource_group.main.name}"
      config:
        use-forwarded-headers: "true"
        compute-full-forwarded-for: "true"
        use-proxy-protocol: "false"
        whitelist-source-range: "${join(",", var.allowed_ips)}"
    EOT
  ]
}

# cert-manager for TLS certificate management
resource "helm_release" "cert_manager" {
  count            = 0 # migrated to ArgoCD Application
  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  namespace        = "cert-manager"
  create_namespace = true
  version          = "v1.13.3"

  depends_on = [azurerm_kubernetes_cluster.aks]

  set {
    name  = "installCRDs"
    value = "true"
  }
}

resource "helm_release" "karpenter" {
  count      = 0 # migrated to ArgoCD Application
  name       = "karpenter"
  repository = "oci://mcr.microsoft.com/aks/karpenter"
  chart      = "karpenter"
  namespace  = "kube-system"
  version    = "1.6.1"
  timeout    = 600

  values = [
    <<-EOT
    replicas: 1
    serviceAccount:
      create: true
      name: karpenter-sa
      annotations:
        azure.workload.identity/client-id: "${azurerm_user_assigned_identity.karpenter.client_id}"
    podLabels:
      azure.workload.identity/use: "true"
    settings:
      clusterName: "${var.aks_cluster_name}"
      clusterEndpoint: "${azurerm_kubernetes_cluster.aks.kube_admin_config.0.host}"
    controller:
      env:
        - name: KUBELET_BOOTSTRAP_TOKEN
          value: "${var.karpenter_kubelet_bootstrap_token}"
        - name: SSH_PUBLIC_KEY
          value: "${var.karpenter_ssh_public_key}"
        - name: VNET_SUBNET_ID
          value: "${local.karpenter_subnet_id}"
        - name: VNET_GUID
          value: "${var.karpenter_vnet_guid}"
        - name: NODE_IDENTITIES
          value: "${var.karpenter_node_identities}"
        - name: NETWORK_PLUGIN
          value: "${var.karpenter_network_plugin}"
        - name: NETWORK_PLUGIN_MODE
          value: "${var.karpenter_network_plugin_mode}"
        - name: NETWORK_POLICY
          value: "${var.karpenter_network_policy}"
        - name: ARM_SUBSCRIPTION_ID
          value: "${data.azurerm_client_config.current.subscription_id}"
        - name: AZURE_NODE_RESOURCE_GROUP
          value: "${var.aks_node_resource_group}"
        - name: LOCATION
          value: "${data.azurerm_resource_group.main.location}"
    EOT
  ]

  depends_on = [
    azurerm_kubernetes_cluster.aks,
    azurerm_federated_identity_credential.karpenter,
  ]
}

# Default Karpenter class/pool pinned to Standard_D4s_v3, managed via local Helm chart
resource "helm_release" "karpenter_config" {
  count     = 0 # migrate Karpenter config manifests to GitOps repo before re-enabling
  name      = "karpenter-config"
  chart     = "${path.module}/charts/karpenter"
  namespace = "kube-system"
  timeout   = 600

  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "helm_release" "velero" {
  count            = 0 # migrated to ArgoCD Application
  name             = "velero"
  repository       = "https://vmware-tanzu.github.io/helm-charts"
  chart            = "velero"
  namespace        = "velero"
  create_namespace = true
  version          = "11.1.1"
  timeout          = 900

  values = [
    <<-EOT
    podLabels:
      azure.workload.identity/use: "true"
    initContainers:
      - name: velero-plugin-for-microsoft-azure
        image: velero/velero-plugin-for-microsoft-azure:v1.13.0
        imagePullPolicy: IfNotPresent
        volumeMounts:
          - mountPath: /target
            name: plugins
    serviceAccount:
      server:
        create: true
        name: velero
        annotations:
          azure.workload.identity/client-id: "${azurerm_user_assigned_identity.velero.client_id}"
    credentials:
      useSecret: false
    configuration:
      backupStorageLocation:
        - name: default
          provider: azure
          bucket: ${azurerm_storage_container.velero.name}
          default: true
          config:
            useAAD: "true"
            resourceGroup: ${data.azurerm_resource_group.main.name}
            storageAccount: ${azurerm_storage_account.velero.name}
            storageAccountURI: ${azurerm_storage_account.velero.primary_blob_endpoint}
            subscriptionId: ${data.azurerm_client_config.current.subscription_id}
      uploaderType: kopia
      defaultVolumesToFsBackup: true
    snapshotsEnabled: false
    deployNodeAgent: true
    schedules:
      daily:
        disabled: false
        schedule: "${var.velero_backup_schedule}"
        template:
          ttl: "${var.velero_backup_ttl}"
    EOT
  ]

  depends_on = [
    azurerm_kubernetes_cluster.aks,
    azurerm_federated_identity_credential.velero,
    azurerm_storage_container.velero,
  ]
}

resource "helm_release" "datadog_operator" {
  count            = 0 # migrated to ArgoCD Application
  name             = "datadog-operator"
  repository       = "https://helm.datadoghq.com"
  chart            = "datadog-operator"
  namespace        = "datadog"
  create_namespace = true
  version          = "2.18.1"
  timeout          = 600

  lifecycle {
    precondition {
      condition     = length(trimspace(var.datadog_api_key)) > 0
      error_message = "datadog_api_key must be set when datadog_enabled=true"
    }
  }

  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "kubernetes_secret" "datadog_api_key" {
  count = 0 # managed by ArgoCD

  metadata {
    name      = "datadog-secret"
    namespace = "datadog"
  }

  data = {
    "api-key" = var.datadog_api_key
  }

  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "kubectl_manifest" "datadog_agent" {
  count = 0 # managed by ArgoCD

  yaml_body = <<-YAML
    apiVersion: datadoghq.com/v2alpha1
    kind: DatadogAgent
    metadata:
      name: datadog
      namespace: datadog
    spec:
      global:
        clusterName: ${var.aks_cluster_name}
        site: ${var.datadog_site}
        credentials:
          apiSecret:
            secretName: datadog-secret
            keyName: api-key
      features:
        logCollection:
          enabled: true
          containerCollectAll: true
        apm:
          enabled: true
        orchestratorExplorer:
          enabled: true
        kubeStateMetricsCore:
          enabled: true
  YAML

  depends_on = [azurerm_kubernetes_cluster.aks]
}

# Kyverno policy engine (admission control + policy reports)
resource "helm_release" "kyverno" {
  count            = 0 # migrated to ArgoCD Application
  name             = "kyverno"
  repository       = "https://kyverno.github.io/kyverno/"
  chart            = "kyverno"
  namespace        = "kyverno"
  create_namespace = true
  version          = "3.3.7"
  timeout          = 600

  depends_on = [azurerm_kubernetes_cluster.aks]

  values = [
    <<-EOT
    crds:
      install: true
    EOT
  ]
}

# Starter Kyverno policies managed by Helm chart files
resource "helm_release" "kyverno_policies" {
  count     = 0 # migrate Kyverno policies to GitOps repo before re-enabling
  name      = "kyverno-policies"
  chart     = "${path.module}/charts/kyverno"
  namespace = "kyverno"
  timeout   = 600

  depends_on = [azurerm_kubernetes_cluster.aks]
}

# Let's Encrypt production issuer — DNS-01 via Cloudflare for all certificates
# (HTTP-01 won't work because nginx whitelist-source-range blocks Let's Encrypt validators)
resource "kubectl_manifest" "cluster_issuer_prod" {
  count = 0 # managed by ArgoCD

  yaml_body = <<-YAML
    apiVersion: cert-manager.io/v1
    kind: ClusterIssuer
    metadata:
      name: letsencrypt-prod
    spec:
      acme:
        server: https://acme-v02.api.letsencrypt.org/directory
        email: ${var.letsencrypt_email}
        privateKeySecretRef:
          name: letsencrypt-prod
        solvers:
          - dns01:
              cloudflare:
                apiTokenSecretRef:
                  name: cloudflare-api-token
                  key: api-token
  YAML

  depends_on = [azurerm_kubernetes_cluster.aks]
}

# Cloudflare API token secret for cert-manager DNS-01 challenges
resource "kubernetes_secret" "cloudflare_api_token" {
  count = 0 # managed by ArgoCD

  metadata {
    name      = "cloudflare-api-token"
    namespace = "cert-manager"
  }

  data = {
    api-token = var.cloudflare_api_token
  }

  depends_on = [azurerm_kubernetes_cluster.aks]
}

# ArgoCD with ClusterIP service and TLS ingress
resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  namespace        = "argocd"
  create_namespace = true
  version          = "5.51.6"
  timeout          = 600

  values = [
    <<-EOT
    server:
      service:
        type: ClusterIP
      ingress:
        enabled: true
        ingressClassName: nginx
        annotations:
          cert-manager.io/cluster-issuer: letsencrypt-prod
          nginx.ingress.kubernetes.io/force-ssl-redirect: "true"
        hosts:
          - ${var.argocd_hostname}
        tls:
          - secretName: argocd-server-tls
            hosts:
              - ${var.argocd_hostname}
    configs:
      params:
        server.insecure: "true"
      cm:
        url: "https://${var.argocd_hostname}"
        oidc.config: |
          name: Azure Entra ID
          issuer: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/v2.0
          clientID: ${azuread_application.argocd.client_id}
          clientSecret: $oidc.azure.clientSecret
          requestedIDTokenClaims:
            groups:
              essential: true
          requestedScopes:
            - openid
            - profile
            - email
      secret:
        extra:
          oidc.azure.clientSecret: "${azuread_application_password.argocd.value}"
      rbac:
        policy.default: role:readonly
        policy.csv: |
          p, role:admin, applications, *, */*, allow
          p, role:admin, clusters, get, *, allow
          p, role:admin, repositories, *, *, allow
          p, role:readonly, applications, get, */*, allow
          p, role:readonly, clusters, get, *, allow
          g, ${azuread_group.aks_admins.object_id}, role:admin
          g, ${azuread_group.aks_developers.object_id}, role:admin
          g, ${azuread_group.aks_viewers.object_id}, role:readonly
    EOT
  ]

  depends_on = [
    azurerm_kubernetes_cluster.aks,
    azuread_application_password.argocd,
  ]
}

## ArgoCD addon Applications are no longer managed by Terraform.
## Apply `argocd/root-app.yaml` once after ArgoCD install and let ArgoCD own addon lifecycle.

# Teleport Community Edition — self-hosted auth+proxy+kubernetes in standalone mode
resource "helm_release" "teleport" {
  count            = var.in_cluster_resources_enabled ? 1 : 0
  name             = "teleport-cluster"
  repository       = "https://charts.releases.teleport.dev"
  chart            = "teleport-cluster"
  namespace        = "teleport"
  create_namespace = true
  version          = "16.4.3"
  timeout          = 1200
  wait             = false

  depends_on = [
    azurerm_kubernetes_cluster.aks,
    helm_release.argocd,
  ]

  values = [
    <<-EOT
    chartMode: standalone
    clusterName: ${var.teleport_hostname}
    kubeClusterName: aks-cluster

    persistence:
      enabled: true
      volumeSize: 10Gi

    highAvailability:
      certManager:
        enabled: true
        addCommonName: true
        issuerName: letsencrypt-prod
        issuerKind: ClusterIssuer

    service:
      type: LoadBalancer
      spec:
        loadBalancerSourceRanges: ${jsonencode(concat(var.allowed_ips, [data.azurerm_subnet.subnet1.address_prefixes[0]]))}

    auth:
      teleportConfig:
        auth_service:
          authentication:
            type: local
            second_factor: "on"
            webauthn:
              rp_id: ${var.teleport_hostname}
    EOT
  ]
}

resource "null_resource" "teleport_setup" {
  count = var.in_cluster_resources_enabled ? 1 : 0

  triggers = {
    teleport_release_id = helm_release.teleport[0].id
    setup_script_hash   = "v3-recreate-admin"
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail

      # Authenticate and get kubeconfig
      az login --identity --allow-no-subscriptions
      az aks get-credentials -g ${var.resource_group_name} -n ${var.aks_cluster_name} --admin --overwrite-existing

      # Wait for teleport-cluster-auth deployment to be ready
      kubectl rollout status deploy/teleport-cluster-auth -n teleport --timeout=300s

      # Create node join token (ignore error if already exists)
      kubectl exec -n teleport deploy/teleport-cluster-auth -- \
        tctl tokens add --type=node --value='${var.teleport_node_token}' --ttl=87600h || true

      # Create kube-admin role with full Kubernetes access
      kubectl exec -i -n teleport deploy/teleport-cluster-auth -- \
        tctl create -f <<'ROLE'
      kind: role
      version: v7
      metadata:
        name: kube-admin
      spec:
        allow:
          kubernetes_labels:
            '*': '*'
          kubernetes_groups:
            - system:masters
          kubernetes_users:
            - admin
          kubernetes_resources:
            - kind: '*'
              namespace: '*'
              name: '*'
              verbs: ['*']
          logins:
            - root
            - azureuser
          node_labels:
            '*': '*'
      ROLE

      # Create admin user if missing, otherwise update roles/logins
      kubectl exec -n teleport deploy/teleport-cluster-auth -- \
        tctl users add admin --roles=access,editor,kube-admin --logins=root,azureuser || \
      kubectl exec -n teleport deploy/teleport-cluster-auth -- \
        tctl users update admin --set-roles=access,editor,kube-admin --set-logins=root,azureuser
    EOT
  }

  depends_on = [helm_release.teleport[0]]
}

# Look up AKS-managed VMSS in node resource group
data "azurerm_resources" "aks_vmss" {
  resource_group_name = var.aks_node_resource_group
  type                = "Microsoft.Compute/virtualMachineScaleSets"
  depends_on          = [azurerm_kubernetes_cluster.aks]
}

# Teleport node agent — installed directly on AKS node VMs via RunCommand extension
# (CustomScript can't be used — AKS already occupies that handler slot)
resource "azurerm_virtual_machine_scale_set_extension" "teleport_node" {
  count                        = var.in_cluster_resources_enabled ? 1 : 0
  name                         = "teleport-node-agent"
  virtual_machine_scale_set_id = data.azurerm_resources.aks_vmss.resources[0].id
  publisher                    = "Microsoft.CPlat.Core"
  type                         = "RunCommandLinux"
  type_handler_version         = "1.0"
  auto_upgrade_minor_version   = true

  settings = jsonencode({
    script = base64encode(join("\n", [
      "#!/bin/bash",
      "set -euo pipefail",
      "TELEPORT_VERSION=\"16.4.3\"",
      "echo -n '${var.teleport_node_token}' > /etc/teleport-token",
      "chmod 600 /etc/teleport-token",
      "curl -sL https://goteleport.com/static/install.sh | bash -s $TELEPORT_VERSION",
      "cat > /etc/teleport.yaml <<'TELEPORTEOF'",
      "version: v3",
      "teleport:",
      "  proxy_server: ${var.teleport_hostname}:443",
      "  join_params:",
      "    token_name: /etc/teleport-token",
      "    method: token",
      "  log:",
      "    severity: INFO",
      "ssh_service:",
      "  enabled: true",
      "  labels:",
      "    env: staging",
      "auth_service:",
      "  enabled: false",
      "proxy_service:",
      "  enabled: false",
      "TELEPORTEOF",
      "systemctl enable teleport",
      "systemctl restart teleport",
    ]))
  })

  depends_on = [azurerm_kubernetes_cluster.aks, helm_release.teleport[0]]
}

resource "null_resource" "vmss_update_instances" {
  count = var.in_cluster_resources_enabled ? 1 : 0

  triggers = {
    extension_settings = azurerm_virtual_machine_scale_set_extension.teleport_node[0].settings
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail

      az login --identity --allow-no-subscriptions

      # Get VMSS name and resource group
      VMSS_ID="${data.azurerm_resources.aks_vmss.resources[0].id}"
      RG=$(echo "$VMSS_ID" | grep -oP '(?i)resourceGroups/\K[^/]+')
      VMSS_NAME=$(echo "$VMSS_ID" | grep -oP '(?i)virtualMachineScaleSets/\K[^/]+')

      # Get all instance IDs
      INSTANCE_IDS=$(az vmss list-instances -g "$RG" -n "$VMSS_NAME" --query "[].instanceId" -o tsv)

      # Update all instances to apply the extension
      az vmss update-instances -g "$RG" -n "$VMSS_NAME" --instance-ids $INSTANCE_IDS
    EOT
  }

  depends_on = [azurerm_virtual_machine_scale_set_extension.teleport_node[0]]
}

# Cloudflare DNS records
resource "cloudflare_record" "argocd" {
  zone_id         = var.cloudflare_zone_id
  name            = "argocd"
  value           = azurerm_public_ip.nginx_ingress.ip_address
  type            = "A"
  proxied         = false
  allow_overwrite = true
}

resource "cloudflare_record" "spinnaker" {
  count           = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0
  zone_id         = var.cloudflare_zone_id
  name            = "spinnaker"
  value           = azurerm_public_ip.nginx_ingress.ip_address
  type            = "A"
  proxied         = false
  allow_overwrite = true
}

# --- Spinnaker via OpsMx Helm Chart (standalone Halyard) ---

# One-time cleanup of Spinnaker Operator remnants from the cluster
resource "null_resource" "cleanup_operator" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  triggers = {
    migration = "operator-to-halyard-v1"
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      az login --identity --allow-no-subscriptions
      az aks get-credentials -g ${var.resource_group_name} -n ${var.aks_cluster_name} --admin --overwrite-existing

      # Remove finalizers from SpinnakerService CRs to prevent hang
      kubectl get spinnakerservice -n spinnaker -o name 2>/dev/null | while read cr; do
        kubectl patch "$cr" -n spinnaker --type=merge -p '{"metadata":{"finalizers":null}}' 2>/dev/null || true
      done || true

      # Delete SpinnakerService CRs and operator
      kubectl delete spinnakerservice --all -n spinnaker --timeout=30s 2>/dev/null || true
      kubectl delete deployment spinnaker-operator -n spinnaker-operator --timeout=30s 2>/dev/null || true

      # Delete validating webhooks
      kubectl get validatingwebhookconfiguration -o name 2>/dev/null | grep -i spinnaker | xargs -r kubectl delete --ignore-not-found || true

      # Delete CRDs and operator namespace
      kubectl delete crd spinnakerservices.spinnaker.io spinnakeraccounts.spinnaker.io --timeout=60s 2>/dev/null || true
      kubectl delete namespace spinnaker-operator --timeout=60s 2>/dev/null || true

      echo "Operator cleanup complete"
    EOT
  }

  depends_on = [azurerm_kubernetes_cluster.aks]
}

# Azure Blob Storage container for Spinnaker front50 persistent storage
data "azurerm_storage_account" "tfstate" {
  name                = "tfstatew27h0c4b"
  resource_group_name = "rg-terraform-state"
}

resource "azurerm_storage_container" "spinnaker" {
  count                 = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0
  name                  = "spinnaker"
  storage_account_name  = data.azurerm_storage_account.tfstate.name
  container_access_type = "private"
}

resource "kubernetes_namespace" "spinnaker" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name = "spinnaker"
  }
  depends_on = [azurerm_kubernetes_cluster.aks]
}

# Storage account key secret for Spinnaker front50 AZS access
resource "kubernetes_secret" "spinnaker_azs" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name      = "spinnaker-azs"
    namespace = "spinnaker"
  }
  data = {
    storageAccountKey = data.azurerm_storage_account.tfstate.primary_access_key
  }
  depends_on = [kubernetes_namespace.spinnaker[0]]
}

# Standalone Redis for Spinnaker (the chart's bundled Bitnami Redis sub-chart
# is broken — all versioned tags removed from Docker Hub)
resource "kubernetes_deployment" "spinnaker_redis" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name      = "spin-redis"
    namespace = "spinnaker"
  }
  spec {
    replicas = 1
    selector {
      match_labels = { app = "spin-redis" }
    }
    template {
      metadata {
        labels = { app = "spin-redis" }
      }
      spec {
        node_selector = {
          workload-type = "spot"
        }

        toleration {
          key      = "workload-type"
          operator = "Equal"
          value    = "spot"
          effect   = "NoSchedule"
        }

        container {
          name  = "redis"
          image = "redis:7-alpine"
          port {
            container_port = 6379
          }
          command = ["redis-server", "--save", "", "--appendonly", "no"]
        }
      }
    }
  }
  depends_on = [kubernetes_namespace.spinnaker[0]]
}

resource "kubernetes_service" "spinnaker_redis" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name      = "spin-redis"
    namespace = "spinnaker"
  }
  spec {
    selector = { app = "spin-redis" }
    port {
      port        = 6379
      target_port = 6379
    }
  }
  depends_on = [kubernetes_namespace.spinnaker[0]]
}

# Pre-upgrade normalization: reset Gate readiness probe to Halyard-compatible form
# before Helm upgrade hook runs. This avoids probe merge conflicts in hal deploy apply.
resource "null_resource" "spinnaker_pre_upgrade" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  triggers = {
    main_tf_hash       = filesha256("${path.module}/main.tf")
    spinnaker_hostname = var.spinnaker_hostname
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      az login --identity --allow-no-subscriptions
      az aks get-credentials -g ${var.resource_group_name} -n ${var.aks_cluster_name} --admin --overwrite-existing

      if kubectl get deployment spin-gate -n spinnaker >/dev/null 2>&1; then
        echo "Normalizing spin-gate readiness probe to exec /health before Helm upgrade"
        kubectl patch deployment spin-gate -n spinnaker --type=json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe","value":{"exec":{"command":["wget","--no-check-certificate","--spider","-q","http://localhost:8084/health"]},"initialDelaySeconds":60,"periodSeconds":10,"timeoutSeconds":1,"successThreshold":1,"failureThreshold":6}}]' || true
      else
        echo "spin-gate deployment not present yet; skipping pre-upgrade normalization"
      fi
    EOT
  }

  depends_on = [azurerm_kubernetes_cluster.aks, kubernetes_namespace.spinnaker[0]]
}

resource "helm_release" "spinnaker" {
  count            = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0
  name             = "spinnaker"
  repository       = "https://opsmx.github.io/spinnaker-helm/"
  chart            = "spinnaker"
  namespace        = "spinnaker"
  create_namespace = false
  version          = "2.2.20"
  timeout          = 900
  wait_for_jobs    = false # Install job's hal deploy apply generates invalid specs; we fix in post-deploy

  depends_on = [
    null_resource.cleanup_operator[0],
    azurerm_kubernetes_cluster.aks,
    kubernetes_namespace.spinnaker[0],
    null_resource.spinnaker_pre_upgrade[0],
    kubernetes_deployment.spinnaker_redis[0],
    kubernetes_service.spinnaker_redis[0],
    kubernetes_secret.spinnaker_azs[0],
    helm_release.argocd,
  ]

  values = [
    <<-EOT
    halyard:
      spinnakerVersion: "2025.4.1"
      image:
        repository: us-docker.pkg.dev/spinnaker-community/docker/halyard
        tag: "2025.4.1"
      persistence:
        enabled: true

      # Set UI/API base URLs (do NOT use hal config security authn oauth2 — generates old-style properties)
      additionalScripts:
        enabled: false
        create: true
        data:
          configure_security.sh: |
            $HAL_COMMAND config security authn oauth2 edit \
              --provider azure \
              --client-id "${azuread_application.spinnaker[0].client_id}" \
              --client-secret "${azuread_application_password.spinnaker[0].value}" \
              --user-authorization-uri "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/authorize" \
              --access-token-uri "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/token" \
              --user-info-uri "https://graph.microsoft.com/oidc/userinfo" \
              --scope "openid,profile,email" \
              --pre-established-redirect-uri "https://${var.spinnaker_hostname}" \
              --user-info-mapping-email email \
              --user-info-mapping-first-name given_name \
              --user-info-mapping-last-name family_name \
              --user-info-mapping-username name
            $HAL_COMMAND config security authn oauth2 enable
            $HAL_COMMAND config security ui edit \
              --override-base-url "https://${var.spinnaker_hostname}"
            $HAL_COMMAND config security api edit \
              --override-base-url "https://${var.spinnaker_hostname}/gate" \
              --cors-access-pattern "https://${var.spinnaker_hostname}"

      # Spring Boot 3 OAuth2 config for Gate (new property names)
      additionalProfileConfigMaps:
        data:
          spinnaker-local.yml: |
            services:
              redis:
                baseUrl: "redis://spin-redis:6379"
          deck.yml: |
            authEnabled: true
          gate-local.yml: |
            spring:
              security:
                oauth2:
                  client:
                    registration:
                      azure:
                        client-id: "${azuread_application.spinnaker[0].client_id}"
                        client-secret: "${azuread_application_password.spinnaker[0].value}"
                        scope: openid,profile,email
                        redirect-uri: "https://${var.spinnaker_hostname}/gate/login/oauth2/code/azure"
                        authorization-grant-type: authorization_code
                    provider:
                      azure:
                        authorization-uri: "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/authorize"
                        token-uri: "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/token"
                        jwk-set-uri: "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/discovery/v2.0/keys"
                        user-name-attribute: name
            security:
              oauth2:
                enabled: true
                client:
                  clientId: "${azuread_application.spinnaker[0].client_id}"
                userInfoMapping:
                  email: email
                  firstName: given_name
                  lastName: family_name
                  username: name
              redirectUrl: "https://${var.spinnaker_hostname}"
              redirectHostPattern: ".*"
            cors:
              allowedOriginsPattern: "https://${var.spinnaker_hostname}"
            management:
              health:
                downstreamServices:
                  enabled: false
            server:
              servlet:
                context-path: /gate
                session:
                  cookie:
                    same-site: lax
              tomcat:
                protocolHeader: X-Forwarded-Proto
                remoteIpHeader: X-Forwarded-For
                internalProxies: ".*"

      # Service settings: Redis, Gate env vars
      additionalServiceSettings:
        redis.yml:
          overrideBaseUrl: "redis://spin-redis:6379"
          skipLifeCycleManagement: true
        gate.yml:
          env:
            MANAGEMENT_ENDPOINTS_WEB_BASE_PATH: "/"
            SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_JWK_SET_URI: "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/discovery/v2.0/keys"
            SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_USER_INFO_URI: ""
            SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_USER_NAME_ATTRIBUTE: "name"
            SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_AZURE_SCOPE: "openid,profile,email"
          kubernetes:
            readinessProbe:
              httpGet:
                path: /gate/health
                port: 8084
              initialDelaySeconds: 60
              periodSeconds: 10
              failureThreshold: 6
              successThreshold: 1
        igor.yml:
          env:
            JAVA_OPTS: "-XX:MaxRAMPercentage=50.0 --add-opens java.base/sun.net=ALL-UNNAMED"

    # Disable bundled Redis and MinIO (we deploy Redis separately, use Azure Blob for front50)
    redis:
      enabled: false
    minio:
      enabled: false

    # Azure Blob Storage for front50
    azs:
      enabled: true
      storageAccountName: "${data.azurerm_storage_account.tfstate.name}"
      accessKey: "${data.azurerm_storage_account.tfstate.primary_access_key}"
      containerName: "spinnaker"

    # Disable chart-managed ingresses (we manage them separately)
    ingress:
      enabled: false
    ingressGate:
      enabled: false

    # Use in-cluster service account
    kubeConfig:
      enabled: false
    EOT
  ]
}

# Post-deploy fixes: Halyard's PVC persists stale config and it hardcodes /health readiness probe.
# This resource runs after every Helm revision to fix both issues.
resource "null_resource" "spinnaker_post_deploy" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  triggers = {
    helm_revision = helm_release.spinnaker[0].metadata[0].revision
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-BASH
      set -euo pipefail
      az login --identity --output none
      mkdir -p ~/bin
      export PATH=~/bin:$PATH
      if ! command -v kubectl &>/dev/null; then
        curl -sL "https://dl.k8s.io/release/$(curl -sL https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl" -o ~/bin/kubectl && chmod +x ~/bin/kubectl
      fi
      az aks get-credentials --resource-group rg-network --name aks-cluster --admin --overwrite-existing

      HAL_POD="spinnaker-spinnaker-halyard-0"

      # Wait for any existing install job to complete first
      echo "Waiting for install job to complete..."
      kubectl wait --for=condition=complete job/spinnaker-install-using-hal -n spinnaker --timeout=600s 2>/dev/null || true

      # Fix 1: Update redis.yml on Halyard PVC for future hal deploy apply runs
      echo "Fixing redis.yml on Halyard PVC..."
      kubectl exec -n spinnaker "$HAL_POD" -- bash -c \
        'mkdir -p /home/spinnaker/.hal/default/service-settings && printf "overrideBaseUrl: redis://spin-redis:6379\nskipLifeCycleManagement: true\n" > /home/spinnaker/.hal/default/service-settings/redis.yml'
      kubectl exec -n spinnaker "$HAL_POD" -- cat /home/spinnaker/.hal/default/service-settings/redis.yml || true

      # Fix 2: Set Redis URL via env var on ALL services (bypasses stale Halyard ConfigMaps)
      # hal deploy apply generates null values that K8s rejects, so we patch directly instead
      REDIS_URL="redis://spin-redis:6379"
      for SVC in clouddriver rosco echo front50 igor orca gate; do
        echo "Setting SERVICES_REDIS_BASEURL on spin-$SVC..."
        kubectl set env deployment/spin-$SVC -n spinnaker "SERVICES_REDIS_BASEURL=$REDIS_URL" 2>/dev/null || true
      done

      # Fix 3: Patch Gate readiness probe to /gate/health (context-path is /gate)
      echo "Patching Gate readiness probe to /gate/health..."
      kubectl patch deployment spin-gate -n spinnaker --type=json -p \
        '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe","value":{"httpGet":{"path":"/gate/health","port":8084},"initialDelaySeconds":60,"periodSeconds":10,"failureThreshold":6,"successThreshold":1}}]' 2>/dev/null || true

      # Fix 4: Pin Spinnaker workloads to spot NodePool
      echo "Applying spot nodeSelector/toleration to Spinnaker workloads..."
      for DEP in $(kubectl get deploy -n spinnaker -o name 2>/dev/null); do
        kubectl patch "$DEP" -n spinnaker --type=merge -p \
          '{"spec":{"template":{"spec":{"nodeSelector":{"workload-type":"spot"},"tolerations":[{"key":"workload-type","operator":"Equal","value":"spot","effect":"NoSchedule"}]}}}}' 2>/dev/null || true
      done

      for STS in $(kubectl get statefulset -n spinnaker -o name 2>/dev/null); do
        kubectl patch "$STS" -n spinnaker --type=merge -p \
          '{"spec":{"template":{"spec":{"nodeSelector":{"workload-type":"spot"},"tolerations":[{"key":"workload-type","operator":"Equal","value":"spot","effect":"NoSchedule"}]}}}}' 2>/dev/null || true
      done

      # Wait for all services to roll out (env change triggers rollouts)
      for SVC in clouddriver rosco echo front50 igor orca gate; do
        echo "Waiting for spin-$SVC rollout..."
        kubectl rollout status deployment/spin-$SVC -n spinnaker --timeout=300s 2>/dev/null || true
      done
    BASH
  }

  depends_on = [helm_release.spinnaker[0]]
}

resource "kubectl_manifest" "spinnaker_ingress" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  yaml_body = <<-YAML
    apiVersion: networking.k8s.io/v1
    kind: Ingress
    metadata:
      name: spinnaker-deck
      namespace: spinnaker
      annotations:
        cert-manager.io/cluster-issuer: letsencrypt-prod
        nginx.ingress.kubernetes.io/force-ssl-redirect: "true"
    spec:
      ingressClassName: nginx
      tls:
        - secretName: spinnaker-tls
          hosts:
            - ${var.spinnaker_hostname}
      rules:
        - host: ${var.spinnaker_hostname}
          http:
            paths:
              - path: /
                pathType: Prefix
                backend:
                  service:
                    name: spin-deck
                    port:
                      number: 9000
  YAML

  depends_on = [helm_release.spinnaker[0]]
}

resource "kubectl_manifest" "spinnaker_gate_ingress" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  yaml_body = <<-YAML
    apiVersion: networking.k8s.io/v1
    kind: Ingress
    metadata:
      name: spinnaker-gate
      namespace: spinnaker
      annotations:
        nginx.ingress.kubernetes.io/force-ssl-redirect: "true"
        nginx.ingress.kubernetes.io/proxy-buffer-size: "8k"
    spec:
      ingressClassName: nginx
      tls:
        - secretName: spinnaker-tls
          hosts:
            - ${var.spinnaker_hostname}
      rules:
        - host: ${var.spinnaker_hostname}
          http:
            paths:
              - path: /gate
                pathType: Prefix
                backend:
                  service:
                    name: spin-gate
                    port:
                      number: 8084
  YAML

  depends_on = [helm_release.spinnaker[0]]
}

# Intercept Gate's default post-logout redirect and send to Azure AD logout
resource "kubectl_manifest" "spinnaker_logout_redirect" {
  count = var.spinnaker_enabled && var.in_cluster_resources_enabled ? 1 : 0

  yaml_body = <<-YAML
    apiVersion: networking.k8s.io/v1
    kind: Ingress
    metadata:
      name: spinnaker-gate-logout
      namespace: spinnaker
      annotations:
        nginx.ingress.kubernetes.io/temporal-redirect: "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/logout?post_logout_redirect_uri=https://${var.spinnaker_hostname}/"
    spec:
      ingressClassName: nginx
      tls:
        - secretName: spinnaker-tls
          hosts:
            - ${var.spinnaker_hostname}
      rules:
        - host: ${var.spinnaker_hostname}
          http:
            paths:
              - path: /gate/auth/loggedOut
                pathType: Exact
                backend:
                  service:
                    name: spin-gate
                    port:
                      number: 8084
              - path: /auth/loggedOut
                pathType: Exact
                backend:
                  service:
                    name: spin-gate
                    port:
                      number: 8084
  YAML

  depends_on = [helm_release.spinnaker[0]]
}

# Read actual LB IP assigned by AKS (no pre-created PIP for teleport)
data "kubernetes_service" "teleport" {
  count = var.in_cluster_resources_enabled ? 1 : 0

  metadata {
    name      = "teleport-cluster"
    namespace = "teleport"
  }

  depends_on = [helm_release.teleport[0]]
}

resource "cloudflare_record" "teleport" {
  count   = var.in_cluster_resources_enabled && length(local.teleport_lb_ip) > 0 ? 1 : 0
  zone_id = var.cloudflare_zone_id
  name    = "teleport"
  value   = local.teleport_lb_ip
  type    = "A"
  proxied = false
}
