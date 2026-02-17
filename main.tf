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

  gate_local_yml = yamlencode({
    security = {
      oauth2 = {
        enabled = true
        client = {
          clientId             = azuread_application.spinnaker.client_id
          clientSecret         = azuread_application_password.spinnaker.value
          accessTokenUri       = "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/token"
          userAuthorizationUri = "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/authorize"
          scope                = "openid profile email User.Read"
        }
        resource = {
          userInfoUri = "https://graph.microsoft.com/v1.0/me"
        }
        userInfoMapping = {
          email     = "userPrincipalName"
          firstName = "givenName"
          lastName  = "surname"
          username  = "userPrincipalName"
        }
      }
      redirectUrl         = "https://${var.spinnaker_hostname}"
      redirectHostPattern = ".*"
      logoutRedirectUrl   = "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/logout?post_logout_redirect_uri=https://${var.spinnaker_hostname}/"
    }
    cors = {
      allowedOriginsPattern = "https://${var.spinnaker_hostname}"
    }
    server = {
      servlet = {
        context-path = "/gate"
        session = {
          cookie = {
            same-site = "lax"
          }
        }
      }
      tomcat = {
        protocolHeader  = "X-Forwarded-Proto"
        remoteIpHeader  = "X-Forwarded-For"
        internalProxies = ".*"
      }
    }
  })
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

      # Create admin user (ignore error if already exists)
      kubectl exec -n teleport deploy/teleport-cluster-auth -- \
        tctl users add admin --roles=access,editor --logins=root,azureuser || true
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

# Halyard additional scripts configmap for Spinnaker OAuth2 setup
resource "kubectl_manifest" "spinnaker_halyard_config" {
  yaml_body = <<-YAML
    apiVersion: v1
    kind: ConfigMap
    metadata:
      name: my-halyard-config
      namespace: spinnaker
    data:
      config.sh: |
        $HAL_COMMAND config security authn oauth2 edit \
          --client-id ${azuread_application.spinnaker.client_id} \
          --client-secret '${azuread_application_password.spinnaker.value}' \
          --pre-established-redirect-uri https://${var.spinnaker_hostname}/gate/login \
          --user-info-uri https://graph.microsoft.com/v1.0/me \
          --access-token-uri https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/token \
          --user-authorization-uri https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/authorize \
          --scope openid,profile,email,User.Read \
          --user-info-mapping-email userPrincipalName \
          --user-info-mapping-first-name givenName \
          --user-info-mapping-last-name surname \
          --user-info-mapping-username userPrincipalName
        $HAL_COMMAND config security authn oauth2 enable
        $HAL_COMMAND config security ui edit \
          --override-base-url https://${var.spinnaker_hostname}
        $HAL_COMMAND config security api edit \
          --override-base-url https://${var.spinnaker_hostname}/gate \
          --cors-access-pattern https://${var.spinnaker_hostname}
  YAML

  depends_on = [kubectl_manifest.spinnaker]
}

# Spinnaker deployed via ArgoCD Application
resource "kubectl_manifest" "spinnaker" {
  yaml_body = <<-YAML
    apiVersion: argoproj.io/v1alpha1
    kind: Application
    metadata:
      name: spinnaker
      namespace: argocd
    spec:
      project: default
      source:
        repoURL: https://helmcharts.opsmx.com
        chart: spinnaker
        targetRevision: 2.2.7
        helm:
          valuesObject:
            halyard:
              spinnakerVersion: 1.32.0
              additionalScripts:
                enabled: true
                configMapName: my-halyard-config
                configMapKey: config.sh
                create: false
              additionalProfileConfigMaps:
                data:
                  gate-local.yml: |
                    security:
                      oauth2:
                        enabled: true
                        client:
                          clientId: ${azuread_application.spinnaker.client_id}
                          clientSecret: ${azuread_application_password.spinnaker.value}
                          accessTokenUri: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/token
                          userAuthorizationUri: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/authorize
                          scope: openid profile email User.Read
                        resource:
                          userInfoUri: https://graph.microsoft.com/v1.0/me
                        userInfoMapping:
                          email: userPrincipalName
                          firstName: givenName
                          lastName: surname
                          username: userPrincipalName
                      redirectUrl: https://${var.spinnaker_hostname}
                      redirectHostPattern: .*
                      logoutRedirectUrl: https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/logout?post_logout_redirect_uri=https://${var.spinnaker_hostname}/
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
            redis:
              image:
                registry: docker.io
                repository: bitnami/redis
                tag: latest
            ingress:
              enabled: false
      destination:
        server: https://kubernetes.default.svc
        namespace: spinnaker
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
          - CreateNamespace=true
  YAML

  depends_on = [
    helm_release.argocd,
    helm_release.nginx_ingress,
    helm_release.cert_manager,
    kubectl_manifest.cluster_issuer_prod,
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
                      number: 9000
  YAML

  depends_on = [kubectl_manifest.spinnaker]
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
                      number: 8084
  YAML

  depends_on = [kubectl_manifest.spinnaker]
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
                      number: 8084
  YAML

  depends_on = [kubectl_manifest.spinnaker]
}

# Apply Halyard config and patch Spinnaker deployments
resource "null_resource" "spinnaker_patches" {
  triggers = {
    spinnaker_app_id  = kubectl_manifest.spinnaker.id
    halyard_config_id = kubectl_manifest.spinnaker_halyard_config.id
    gate_config_hash  = sha256(local.gate_local_yml)
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail

      az login --identity --allow-no-subscriptions
      az aks get-credentials -g ${var.resource_group_name} -n ${var.aks_cluster_name} --admin --overwrite-existing

      # Wait for Halyard install job to complete (initial deploy)
      echo "Waiting for Halyard install job..."
      for i in $(seq 1 90); do
        if kubectl get job spinnaker-install-using-hal -n spinnaker &>/dev/null; then
          kubectl wait --for=condition=complete job/spinnaker-install-using-hal -n spinnaker --timeout=60s && break
        fi
        echo "Waiting for install job to appear... ($i/90)"
        sleep 10
      done

      # Wait for Halyard pod to be running
      echo "Waiting for Halyard pod..."
      HAL_POD="spinnaker-spinnaker-halyard-0"
      kubectl wait --for=condition=Ready pod/$HAL_POD -n spinnaker --timeout=300s

      # Write gate-local.yml directly into Halyard profiles (ConfigMap may be stale on disk)
      echo '${base64encode(local.gate_local_yml)}' | base64 -d | \
        kubectl exec -i -n spinnaker "$HAL_POD" -- \
        tee /home/spinnaker/.hal/default/profiles/gate-local.yml > /dev/null

      # Apply Halyard config (OAuth2, CORS, base URLs)
      kubectl exec -n spinnaker "$HAL_POD" -- bash -c '
        HAL_COMMAND="hal --daemon-endpoint http://localhost:8064"
        $HAL_COMMAND config security authn oauth2 edit \
          --client-id ${azuread_application.spinnaker.client_id} \
          --client-secret '"'"'${azuread_application_password.spinnaker.value}'"'"' \
          --pre-established-redirect-uri https://${var.spinnaker_hostname}/gate/login \
          --user-info-uri https://graph.microsoft.com/v1.0/me \
          --access-token-uri https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/token \
          --user-authorization-uri https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/oauth2/v2.0/authorize \
          --scope openid,profile,email,User.Read \
          --user-info-mapping-email userPrincipalName \
          --user-info-mapping-first-name givenName \
          --user-info-mapping-last-name surname \
          --user-info-mapping-username userPrincipalName
        $HAL_COMMAND config security authn oauth2 enable
        $HAL_COMMAND config security ui edit \
          --override-base-url https://${var.spinnaker_hostname}
        $HAL_COMMAND config security api edit \
          --override-base-url https://${var.spinnaker_hostname}/gate \
          --cors-access-pattern https://${var.spinnaker_hostname}
        $HAL_COMMAND deploy apply
      '

      # Wait for Gate and Igor deployments to roll out
      echo "Waiting for Gate rollout..."
      kubectl rollout status deployment/spin-gate -n spinnaker --timeout=300s || true
      echo "Waiting for Igor rollout..."
      kubectl rollout status deployment/spin-igor -n spinnaker --timeout=300s || true

      # Patch Igor JAVA_OPTS to fix Java module access error on Java 17+
      kubectl -n spinnaker set env deployment/spin-igor \
        JAVA_OPTS="-XX:MaxRAMPercentage=50.0 --add-opens java.base/sun.net=ALL-UNNAMED"
      kubectl rollout status deployment/spin-igor -n spinnaker --timeout=120s || true

      # Patch Gate readiness probe for context-path /gate
      kubectl -n spinnaker patch deployment spin-gate --type=json \
        -p='[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/exec/command","value":["wget","--no-check-certificate","--spider","-q","http://localhost:8084/gate/health"]}]'
      kubectl rollout status deployment/spin-gate -n spinnaker --timeout=120s || true
    EOT
  }

  depends_on = [kubectl_manifest.spinnaker, kubectl_manifest.spinnaker_halyard_config]
}

# Diagnostic: check Gate config after deployment
resource "null_resource" "gate_diagnostics" {
  triggers = {
    after_patches = null_resource.spinnaker_patches.id
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -uo pipefail
      az login --identity --allow-no-subscriptions
      az aks get-credentials -g ${var.resource_group_name} -n ${var.aks_cluster_name} --admin --overwrite-existing

      GATE_POD=$(kubectl get pods -n spinnaker -l cluster=spin-gate -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")

      echo "=== gate-local.yml: logoutRedirectUrl ==="
      kubectl exec -n spinnaker spinnaker-spinnaker-halyard-0 -- grep -i 'logout' /home/spinnaker/.hal/default/profiles/gate-local.yml 2>/dev/null || echo "NOT FOUND"

      if [ -n "$GATE_POD" ]; then
        echo ""
        echo "=== Gate pod config: logoutRedirectUrl ==="
        kubectl exec -n spinnaker "$GATE_POD" -- grep -i 'logout' /opt/spinnaker/config/gate-local.yml 2>/dev/null || echo "NOT FOUND"

        echo ""
        echo "=== Test: curl /auth/logout (check redirect location) ==="
        kubectl exec -n spinnaker "$GATE_POD" -- curl -sS -o /dev/null -D- http://localhost:8084/gate/auth/logout 2>/dev/null | head -20 || echo "curl failed"

        echo ""
        echo "=== Deck settings.js (gateUrl + auth) ==="
        DECK_POD=$(kubectl get pods -n spinnaker -l cluster=spin-deck -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
        if [ -n "$DECK_POD" ]; then
          kubectl exec -n spinnaker "$DECK_POD" -- grep -iE 'gateUrl|authEnabled|auth' /opt/deck/html/settings.js 2>/dev/null | head -10 || echo "Not found"
        fi

        echo ""
        echo "=== Gate logs: logout-related (last 500 lines) ==="
        kubectl logs -n spinnaker "$GATE_POD" --tail=500 2>/dev/null | grep -iE 'logout|loggedOut' | tail -10 || echo "No logout lines"
      fi
    EOT
  }

  depends_on = [null_resource.spinnaker_patches]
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
