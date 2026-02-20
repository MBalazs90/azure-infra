output "aks_cluster_name" {
  description = "Name of the AKS cluster"
  value       = azurerm_kubernetes_cluster.aks.name
}

output "aks_cluster_id" {
  description = "ID of the AKS cluster"
  value       = azurerm_kubernetes_cluster.aks.id
}

output "aks_kubeconfig" {
  description = "Kubeconfig for the AKS cluster"
  value       = azurerm_kubernetes_cluster.aks.kube_config_raw
  sensitive   = true
}

output "aks_cluster_fqdn" {
  description = "FQDN of the AKS cluster"
  value       = azurerm_kubernetes_cluster.aks.fqdn
}

output "argocd_namespace" {
  description = "Namespace where ArgoCD is installed"
  value       = helm_release.argocd.namespace
}

output "argocd_admin_password_command" {
  description = "Command to get ArgoCD admin password"
  value       = "kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
}

output "ingress_public_ip" {
  description = "Public IP of the NGINX ingress controller"
  value       = azurerm_public_ip.nginx_ingress.ip_address
}

output "addons_key_vault_name" {
  description = "Azure Key Vault name for addon runtime secrets"
  value       = azurerm_key_vault.addons.name
}

output "external_secrets_identity_client_id" {
  description = "Client ID for External Secrets Workload Identity"
  value       = azurerm_user_assigned_identity.external_secrets.client_id
}

output "addons_secret_seed_commands" {
  description = "Commands to seed Key Vault secrets consumed by External Secrets"
  value       = <<-EOT
    az keyvault secret set --vault-name ${azurerm_key_vault.addons.name} --name cloudflare-api-token --value '<cloudflare_api_token>'
    az keyvault secret set --vault-name ${azurerm_key_vault.addons.name} --name datadog-api-key --value '<datadog_api_key>'
  EOT
}

output "entra_group_ids" {
  description = "Entra ID security group object IDs"
  value = {
    admins     = azuread_group.aks_admins.object_id
    developers = azuread_group.aks_developers.object_id
    viewers    = azuread_group.aks_viewers.object_id
  }
}

# Apply this after Teleport is running:
# terraform output -raw teleport_oidc_connector | kubectl exec -it -n teleport deploy/teleport-cluster -- tctl create -f
output "teleport_oidc_connector" {
  sensitive   = true
  description = "Teleport OIDC connector YAML — apply with: terraform output -raw teleport_oidc_connector | kubectl exec -it -n teleport deploy/teleport-cluster -- tctl create -f"
  value       = <<-EOT
    kind: oidc
    version: v3
    metadata:
      name: azure
    spec:
      issuer_url: "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/v2.0"
      client_id: "${azuread_application.teleport.client_id}"
      client_secret: "${azuread_application_password.teleport.value}"
      redirect_url: "https://${var.teleport_hostname}/v1/webapi/oidc/callback"
      scope: ["openid", "email", "profile", "groups"]
      claims_to_roles:
        - claim: "groups"
          value: "${azuread_group.aks_admins.object_id}"
          roles: ["access", "editor"]
        - claim: "groups"
          value: "${azuread_group.aks_developers.object_id}"
          roles: ["access"]
        - claim: "groups"
          value: "${azuread_group.aks_viewers.object_id}"
          roles: ["reviewer"]
  EOT
}
