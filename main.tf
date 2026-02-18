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

# One-time imports for resources that survived the failed destroy but were removed from state
import {
  to = azurerm_public_ip.nginx_ingress
  id = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/rg-network/providers/Microsoft.Network/publicIPAddresses/pip-nginx-ingress"
}

import {
  to = azurerm_redis_cache.spinnaker
  id = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/rg-network/providers/Microsoft.Cache/redis/redis-spinnaker"
}

import {
  to = azurerm_storage_container.spinnaker
  id = "https://tfstatew27h0c4b.blob.core.windows.net/spinnaker"
}

locals {
  # Use admin kubeconfig so Terraform bypasses Entra ID auth during apply
  kube_config = {
    host                   = azurerm_kubernetes_cluster.aks.kube_admin_config.0.host
    client_certificate     = base64decode(azurerm_kubernetes_cluster.aks.kube_admin_config.0.client_certificate)
    client_key             = base64decode(azurerm_kubernetes_cluster.aks.kube_admin_config.0.client_key)
    cluster_ca_certificate = base64decode(azurerm_kubernetes_cluster.aks.kube_admin_config.0.cluster_ca_certificate)
  }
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

resource "azurerm_kubernetes_cluster" "aks" {
  name                    = var.aks_cluster_name
  location                = data.azurerm_resource_group.main.location
  resource_group_name     = data.azurerm_resource_group.main.name
  dns_prefix              = var.aks_dns_prefix
  kubernetes_version      = var.kubernetes_version
  private_cluster_enabled = true
  private_dns_zone_id     = "System"
  node_resource_group     = var.aks_node_resource_group
  tags                    = var.tags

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

# Let's Encrypt staging issuer (use for testing to avoid rate limits)
resource "kubectl_manifest" "cluster_issuer_staging" {
  yaml_body = <<-YAML
    apiVersion: cert-manager.io/v1
    kind: ClusterIssuer
    metadata:
      name: letsencrypt-staging
    spec:
      acme:
        server: https://acme-staging-v02.api.letsencrypt.org/directory
        email: ${var.letsencrypt_email}
        privateKeySecretRef:
          name: letsencrypt-staging
        solvers:
          - http01:
              ingress:
                ingressClassName: nginx
  YAML

  depends_on = [helm_release.cert_manager]
}

# Let's Encrypt production issuer — DNS-01 via Cloudflare for all certificates
# (HTTP-01 won't work because nginx whitelist-source-range blocks Let's Encrypt validators)
resource "kubectl_manifest" "cluster_issuer_prod" {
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

  depends_on = [helm_release.cert_manager]
}

# Cloudflare API token secret for cert-manager DNS-01 challenges
resource "kubernetes_secret" "cloudflare_api_token" {
  metadata {
    name      = "cloudflare-api-token"
    namespace = "cert-manager"
  }

  data = {
    api-token = var.cloudflare_api_token
  }

  depends_on = [helm_release.cert_manager]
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
    helm_release.nginx_ingress,
    helm_release.cert_manager,
    kubectl_manifest.cluster_issuer_staging,
    kubectl_manifest.cluster_issuer_prod,
    azuread_application_password.argocd,
  ]
}

# Teleport Community Edition — self-hosted auth+proxy+kubernetes in standalone mode
resource "helm_release" "teleport" {
  name             = "teleport-cluster"
  repository       = "https://charts.releases.teleport.dev"
  chart            = "teleport-cluster"
  namespace        = "teleport"
  create_namespace = true
  version          = "16.4.3"
  timeout          = 600

  depends_on = [
    azurerm_kubernetes_cluster.aks,
    helm_release.cert_manager,
    kubectl_manifest.cluster_issuer_prod,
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
  triggers = {
    teleport_release_id = helm_release.teleport.id
    setup_script_hash   = "v2-kube-admin"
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

      # Create admin user with kube-admin role (ignore error if already exists)
      kubectl exec -n teleport deploy/teleport-cluster-auth -- \
        tctl users add admin --roles=access,editor,kube-admin --logins=root,azureuser || \
      kubectl exec -n teleport deploy/teleport-cluster-auth -- \
        tctl users update admin --set-roles=access,editor,kube-admin --set-logins=root,azureuser || true
    EOT
  }

  depends_on = [helm_release.teleport]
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

  depends_on = [azurerm_kubernetes_cluster.aks, helm_release.teleport]
}

resource "null_resource" "vmss_update_instances" {
  triggers = {
    extension_settings = azurerm_virtual_machine_scale_set_extension.teleport_node.settings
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

  depends_on = [azurerm_virtual_machine_scale_set_extension.teleport_node]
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
  zone_id         = var.cloudflare_zone_id
  name            = "spinnaker"
  value           = azurerm_public_ip.nginx_ingress.ip_address
  type            = "A"
  proxied         = false
  allow_overwrite = true
}

# --- Spinnaker Operator ---

resource "kubernetes_namespace" "spinnaker_operator" {
  metadata {
    name = "spinnaker-operator"
  }
  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "kubectl_manifest" "spinnaker_operator_crd" {
  yaml_body  = file("${path.module}/manifests/spinnaker-operator/crds/spinnaker.io_spinnakerservices.yaml")
  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "kubectl_manifest" "spinnaker_operator_accounts_crd" {
  yaml_body  = file("${path.module}/manifests/spinnaker-operator/crds/spinnaker.io_spinnakeraccounts.yaml")
  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "kubectl_manifest" "spinnaker_operator_sa" {
  yaml_body  = file("${path.module}/manifests/spinnaker-operator/cluster/service_account.yaml")
  depends_on = [kubernetes_namespace.spinnaker_operator]
}

resource "kubectl_manifest" "spinnaker_operator_role" {
  yaml_body  = file("${path.module}/manifests/spinnaker-operator/cluster/role.yaml")
  depends_on = [azurerm_kubernetes_cluster.aks]
}

resource "kubectl_manifest" "spinnaker_operator_rolebinding" {
  yaml_body  = file("${path.module}/manifests/spinnaker-operator/cluster/role_binding.yaml")
  depends_on = [kubectl_manifest.spinnaker_operator_sa, kubectl_manifest.spinnaker_operator_role]
}

resource "kubectl_manifest" "spinnaker_operator_deployment" {
  yaml_body = file("${path.module}/manifests/spinnaker-operator/cluster/deployment.yaml")
  depends_on = [
    kubectl_manifest.spinnaker_operator_crd,
    kubectl_manifest.spinnaker_operator_accounts_crd,
    kubectl_manifest.spinnaker_operator_rolebinding,
    kubectl_manifest.spinnaker_operator_service,
  ]
}

resource "kubectl_manifest" "spinnaker_operator_service" {
  yaml_body  = file("${path.module}/manifests/spinnaker-operator/cluster/service.yaml")
  depends_on = [kubernetes_namespace.spinnaker_operator]
}

# Wait for operator deployment to be ready (webhook must be serving)
resource "null_resource" "wait_for_operator" {
  triggers = {
    deployment_yaml = filemd5("${path.module}/manifests/spinnaker-operator/cluster/deployment.yaml")
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      az login --identity --allow-no-subscriptions
      az aks get-credentials -g ${var.resource_group_name} -n ${var.aks_cluster_name} --admin --overwrite-existing
      echo "Waiting for spinnaker-operator deployment to be ready..."
      kubectl rollout status deployment/spinnaker-operator -n spinnaker-operator --timeout=300s
    EOT
  }

  depends_on = [kubectl_manifest.spinnaker_operator_deployment]
}

# Azure Cache for Redis for Spinnaker
resource "azurerm_redis_cache" "spinnaker" {
  name                          = "redis-spinnaker"
  location                      = data.azurerm_resource_group.main.location
  resource_group_name           = data.azurerm_resource_group.main.name
  capacity                      = 0
  family                        = "C"
  sku_name                      = "Basic"
  minimum_tls_version           = "1.2"
  non_ssl_port_enabled          = false
  public_network_access_enabled = true
}

# Azure Blob Storage container for Spinnaker front50 persistent storage
data "azurerm_storage_account" "tfstate" {
  name                = "tfstatew27h0c4b"
  resource_group_name = "rg-terraform-state"
}

resource "azurerm_storage_container" "spinnaker" {
  name                  = "spinnaker"
  storage_account_name  = data.azurerm_storage_account.tfstate.name
  container_access_type = "private"
}

resource "kubernetes_namespace" "spinnaker" {
  metadata {
    name = "spinnaker"
  }
  depends_on = [azurerm_kubernetes_cluster.aks]
}

# Storage account key secret for Spinnaker front50 AZS access
resource "kubernetes_secret" "spinnaker_azs" {
  metadata {
    name      = "spinnaker-azs"
    namespace = "spinnaker"
  }
  data = {
    storageAccountKey = data.azurerm_storage_account.tfstate.primary_access_key
  }
  depends_on = [kubernetes_namespace.spinnaker]
}

# OAuth2 client secret for Spinnaker operator encrypted secret reference
resource "kubernetes_secret" "spinnaker_oauth2" {
  metadata {
    name      = "spinnaker-oauth2"
    namespace = "spinnaker"
  }
  data = {
    clientSecret = azuread_application_password.spinnaker.value
  }
  depends_on = [kubernetes_namespace.spinnaker]
}

# SpinnakerService CRD — declarative Spinnaker configuration
# Applied via null_resource to control webhook deletion timing
resource "local_file" "spinnakerservice_yaml" {
  filename = "${path.module}/generated-spinnakerservice.yaml"
  content  = <<-YAML
    apiVersion: spinnaker.io/v1alpha2
    kind: SpinnakerService
    metadata:
      name: spinnaker
      namespace: spinnaker
    spec:
      spinnakerConfig:
        config:
          version: 2025.4.1
          persistentStorage:
            persistentStoreType: azs
            azs:
              storageAccountName: ${data.azurerm_storage_account.tfstate.name}
              storageAccountKey: encrypted:k8s!n:spinnaker-azs!k:storageAccountKey
              storageContainerName: spinnaker
          security:
            authn:
              oauth2:
                enabled: true
                provider: AZURE
                client:
                  clientId: ${azuread_application.spinnaker.client_id}
                  clientSecret: encrypted:k8s!n:spinnaker-oauth2!k:clientSecret
            uiSecurity:
              overrideBaseUrl: https://${var.spinnaker_hostname}
            apiSecurity:
              overrideBaseUrl: https://${var.spinnaker_hostname}/gate
              corsAccessPattern: https://${var.spinnaker_hostname}
        profiles:
          gate:
            spring:
              security:
                oauth2:
                  client:
                    registration:
                      azure:
                        client-id: ${azuread_application.spinnaker.client_id}
                        client-secret: encrypted:k8s!n:spinnaker-oauth2!k:clientSecret
                        scope: openid,profile,email
                        redirect-uri: https://${var.spinnaker_hostname}/gate/login/oauth2/code/azure
                        authorization-grant-type: authorization_code
                    provider:
                      azure:
                        authorization-uri: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/authorize
                        token-uri: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/token
                        user-name-attribute: name
                        jwk-set-uri: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/discovery/v2.0/keys
            security:
              redirectUrl: https://${var.spinnaker_hostname}
              redirectHostPattern: ".*"
              oauth2:
                userInfoMapping:
                  email: email
                  firstName: given_name
                  lastName: family_name
                  username: name
            cors:
              allowedOriginsPattern: https://${var.spinnaker_hostname}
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
        service-settings:
          redis:
            overrideBaseUrl: rediss://:${urlencode(azurerm_redis_cache.spinnaker.primary_access_key)}@${azurerm_redis_cache.spinnaker.hostname}:${azurerm_redis_cache.spinnaker.ssl_port}
          igor:
            env:
              JAVA_OPTS: "-XX:MaxRAMPercentage=50.0 --add-opens java.base/sun.net=ALL-UNNAMED"
          gate:
            env:
              SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_AZURE_CLIENT_ID: ${azuread_application.spinnaker.client_id}
              SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_AZURE_CLIENT_SECRET: encrypted:k8s!n:spinnaker-oauth2!k:clientSecret
              SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_AZURE_SCOPE: openid,profile,email
              SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_AZURE_REDIRECT_URI: https://${var.spinnaker_hostname}/gate/login/oauth2/code/azure
              SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_AZURE_AUTHORIZATION_GRANT_TYPE: authorization_code
              SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_AUTHORIZATION_URI: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/authorize
              SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_TOKEN_URI: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/token
              SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_USER_NAME_ATTRIBUTE: name
              SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_JWK_SET_URI: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/discovery/v2.0/keys
            kubernetes:
              readinessProbe:
                exec:
                  command: ["wget","--no-check-certificate","--spider","-q","http://localhost:8084/gate/health"]
      expose:
        type: service
        service:
          type: ClusterIP
  YAML
}

resource "null_resource" "spinnakerservice" {
  triggers = {
    config_hash = local_file.spinnakerservice_yaml.content_md5
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      az login --identity --allow-no-subscriptions
      az aks get-credentials -g ${var.resource_group_name} -n ${var.aks_cluster_name} --admin --overwrite-existing

      # Delete all spinnaker validating webhooks to avoid 405/502 from halyard sidecar
      echo "Removing spinnaker admission webhooks..."
      kubectl get validatingwebhookconfiguration -o name 2>/dev/null | grep -i spinnaker | xargs -r kubectl delete --ignore-not-found || true

      # Clean up leftover resources from old Helm charts (Redis + MinIO)
      echo "Cleaning up leftover Redis/MinIO resources..."
      kubectl delete statefulset spinnaker-redis-master spinnaker-redis-replicas -n spinnaker --ignore-not-found 2>/dev/null || true
      kubectl delete pvc -l app.kubernetes.io/name=redis -n spinnaker --ignore-not-found 2>/dev/null || true
      kubectl delete svc spinnaker-redis-headless spinnaker-redis-master spinnaker-redis-replicas -n spinnaker --ignore-not-found 2>/dev/null || true
      kubectl delete deployment spinnaker-minio -n spinnaker --ignore-not-found 2>/dev/null || true
      kubectl delete svc spinnaker-minio -n spinnaker --ignore-not-found 2>/dev/null || true
      kubectl delete pvc spinnaker-minio -n spinnaker --ignore-not-found 2>/dev/null || true
      kubectl delete secret spinnaker-minio -n spinnaker --ignore-not-found 2>/dev/null || true
      sleep 5

      # Restart operator to pick up any CRD changes
      echo "Restarting operator..."
      kubectl rollout restart deployment/spinnaker-operator -n spinnaker-operator 2>/dev/null || true
      kubectl rollout status deployment/spinnaker-operator -n spinnaker-operator --timeout=120s 2>/dev/null || true

      echo "Applying SpinnakerService..."
      kubectl apply -f ${path.module}/generated-spinnakerservice.yaml
      echo "SpinnakerService applied successfully"

      # Wait for operator to create/update Spinnaker deployments
      echo "Waiting 60s for operator to process CRD..."
      sleep 60

      # Scale down operator to prevent it from overwriting our env var overrides.
      # The operator's Halyard sidecar returns 500 and keeps reverting deployment specs.
      echo "Scaling down operator to prevent config overwrites..."
      kubectl scale deployment/spinnaker-operator -n spinnaker-operator --replicas=0
      sleep 5

      # Override critical settings via env vars (Spring Boot env vars > YAML config).

      # Inject Azure Redis URL on all services except Gate (Gate gets it below in one call)
      REDIS_URL="rediss://:${urlencode(azurerm_redis_cache.spinnaker.primary_access_key)}@${azurerm_redis_cache.spinnaker.hostname}:${azurerm_redis_cache.spinnaker.ssl_port}"
      echo "Injecting Redis connection URL on Spinnaker services..."
      for deploy in spin-clouddriver spin-echo spin-front50 spin-igor spin-orca spin-rosco; do
        kubectl set env "deployment/$deploy" -n spinnaker \
          REDIS_CONNECTION="$REDIS_URL" \
          SPRING_SESSION_REDIS_CONFIGURE_ACTION=none \
          2>/dev/null || true
      done

      # Inject ALL Gate env vars in a single call to avoid multiple revisions
      echo "Injecting Gate env vars (Redis + OAuth2 + Session fix)..."
      kubectl set env deployment/spin-gate -n spinnaker \
        REDIS_CONNECTION="$REDIS_URL" \
        SPRING_SESSION_STORE_TYPE=none \
        SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_JWK_SET_URI="https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/discovery/v2.0/keys" \
        SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_USER_INFO_URI= \
        SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_AZURE_USER_NAME_ATTRIBUTE="name" \
        SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_AZURE_SCOPE="openid,profile,email" \
        2>/dev/null || true

      # Restart all services to pick up env var changes
      echo "Restarting all Spinnaker deployments..."
      for deploy in spin-clouddriver spin-echo spin-front50 spin-gate spin-igor spin-orca spin-rosco; do
        kubectl rollout restart "deployment/$deploy" -n spinnaker 2>/dev/null || true
      done
      echo "Waiting for Gate rollout..."
      kubectl rollout status deployment/spin-gate -n spinnaker --timeout=180s 2>/dev/null || true
      echo "Waiting for Clouddriver rollout..."
      kubectl rollout status deployment/spin-clouddriver -n spinnaker --timeout=180s 2>/dev/null || true
    EOT
  }

  depends_on = [
    null_resource.wait_for_operator,
    azurerm_redis_cache.spinnaker,
    kubernetes_secret.spinnaker_azs,
    kubernetes_secret.spinnaker_oauth2,
    helm_release.nginx_ingress,
    helm_release.cert_manager,
    kubectl_manifest.cluster_issuer_prod,
    local_file.spinnakerservice_yaml,
  ]
}

resource "kubectl_manifest" "spinnaker_ingress" {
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
                      number: 443
  YAML

  depends_on = [null_resource.spinnakerservice]
}

resource "kubectl_manifest" "spinnaker_gate_ingress" {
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
                      number: 443
  YAML

  depends_on = [null_resource.spinnakerservice]
}

# Intercept Gate's default post-logout redirect and send to Azure AD logout
resource "kubectl_manifest" "spinnaker_logout_redirect" {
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
                      number: 443
  YAML

  depends_on = [null_resource.spinnakerservice]
}

# Read actual LB IP assigned by AKS (no pre-created PIP for teleport)
data "kubernetes_service" "teleport" {
  metadata {
    name      = "teleport-cluster"
    namespace = "teleport"
  }

  depends_on = [helm_release.teleport]
}

resource "cloudflare_record" "teleport" {
  zone_id = var.cloudflare_zone_id
  name    = "teleport"
  value   = data.kubernetes_service.teleport.status[0].load_balancer[0].ingress[0].ip
  type    = "A"
  proxied = false
}
