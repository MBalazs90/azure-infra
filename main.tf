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
        loadBalancerSourceRanges: ${jsonencode(var.allowed_ips)}

    auth:
      teleportConfig:
        auth_service:
          authentication:
            type: oidc
            second_factor: "on"
            webauthn:
              rp_id: ${var.teleport_hostname}
    EOT
  ]
}

# Teleport node agent — DaemonSet for SSH access to AKS nodes
resource "kubernetes_secret" "teleport_node_token" {
  metadata {
    name      = "teleport-node-token"
    namespace = "teleport"
  }

  data = {
    auth-token = var.teleport_node_token
  }

  depends_on = [helm_release.teleport]
}

resource "kubectl_manifest" "teleport_node_agent_config" {
  yaml_body = <<-YAML
    apiVersion: v1
    kind: ConfigMap
    metadata:
      name: teleport-node-agent-config
      namespace: teleport
    data:
      teleport.yaml: |
        version: v3
        teleport:
          auth_server: teleport-cluster-auth.teleport.svc.cluster.local:3025
          join_params:
            token_name: /etc/teleport-token/auth-token
            method: token
          log:
            severity: INFO
        ssh_service:
          enabled: true
          labels:
            env: staging
        auth_service:
          enabled: false
        proxy_service:
          enabled: false
  YAML

  depends_on = [helm_release.teleport]
}

resource "kubectl_manifest" "teleport_node_agent" {
  yaml_body = <<-YAML
    apiVersion: apps/v1
    kind: DaemonSet
    metadata:
      name: teleport-node-agent
      namespace: teleport
      labels:
        app: teleport-node-agent
    spec:
      selector:
        matchLabels:
          app: teleport-node-agent
      template:
        metadata:
          labels:
            app: teleport-node-agent
        spec:
          hostNetwork: true
          hostPID: true
          dnsPolicy: ClusterFirstWithHostNet
          tolerations:
            - operator: Exists
          containers:
            - name: teleport
              image: public.ecr.aws/gravitational/teleport-distroless:16.4.3
              command: ["/usr/local/bin/teleport"]
              args:
                - start
                - --config=/etc/teleport/teleport.yaml
                - --nodename=$(NODE_NAME)
              env:
                - name: NODE_NAME
                  valueFrom:
                    fieldRef:
                      fieldPath: spec.nodeName
              securityContext:
                privileged: true
              volumeMounts:
                - name: config
                  mountPath: /etc/teleport
                  readOnly: true
                - name: token
                  mountPath: /etc/teleport-token
                  readOnly: true
                - name: teleport-data
                  mountPath: /var/lib/teleport
                - name: host-passwd
                  mountPath: /etc/passwd
                  readOnly: true
                - name: host-shadow
                  mountPath: /etc/shadow
                  readOnly: true
                - name: host-group
                  mountPath: /etc/group
                  readOnly: true
                - name: host-bin
                  mountPath: /bin
                  readOnly: true
                - name: host-sbin
                  mountPath: /sbin
                  readOnly: true
                - name: host-usr-bin
                  mountPath: /usr/bin
                  readOnly: true
                - name: host-usr-sbin
                  mountPath: /usr/sbin
                  readOnly: true
                - name: host-lib
                  mountPath: /lib
                  readOnly: true
                - name: host-usr-lib
                  mountPath: /usr/lib
                  readOnly: true
                - name: host-lib64
                  mountPath: /lib64
                  readOnly: true
                - name: host-home
                  mountPath: /home
                - name: host-root-home
                  mountPath: /root
          volumes:
            - name: config
              configMap:
                name: teleport-node-agent-config
            - name: token
              secret:
                secretName: teleport-node-token
            - name: teleport-data
              hostPath:
                path: /var/lib/teleport-node-agent
                type: DirectoryOrCreate
            - name: host-passwd
              hostPath:
                path: /etc/passwd
            - name: host-shadow
              hostPath:
                path: /etc/shadow
            - name: host-group
              hostPath:
                path: /etc/group
            - name: host-bin
              hostPath:
                path: /bin
            - name: host-sbin
              hostPath:
                path: /sbin
            - name: host-usr-bin
              hostPath:
                path: /usr/bin
            - name: host-usr-sbin
              hostPath:
                path: /usr/sbin
            - name: host-lib
              hostPath:
                path: /lib
            - name: host-usr-lib
              hostPath:
                path: /usr/lib
            - name: host-lib64
              hostPath:
                path: /lib64
            - name: host-home
              hostPath:
                path: /home
            - name: host-root-home
              hostPath:
                path: /root
  YAML

  depends_on = [
    helm_release.teleport,
    kubernetes_secret.teleport_node_token,
    kubectl_manifest.teleport_node_agent_config,
  ]
}

# Cloudflare DNS records
resource "cloudflare_record" "argocd" {
  zone_id = var.cloudflare_zone_id
  name    = "argocd"
  value   = azurerm_public_ip.nginx_ingress.ip_address
  type    = "A"
  proxied = false
}

resource "cloudflare_record" "spinnaker" {
  zone_id = var.cloudflare_zone_id
  name    = "spinnaker"
  value   = azurerm_public_ip.nginx_ingress.ip_address
  type    = "A"
  proxied = false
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
