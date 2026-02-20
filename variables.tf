variable "resource_group_name" {
  description = "Name of the resource group (created by bootstrap)"
  type        = string
  default     = "rg-network"
}

variable "vnet_name" {
  description = "Name of the virtual network (created by bootstrap)"
  type        = string
  default     = "vnet-main"
}

variable "subnet1_name" {
  description = "Name of the first subnet (created by bootstrap)"
  type        = string
  default     = "subnet-1"
}

variable "karpenter_subnet_name" {
  description = "Name of the dedicated subnet for Karpenter-provisioned nodes"
  type        = string
  default     = "subnet-karpenter"
}

variable "karpenter_subnet_address_prefix" {
  description = "Address prefix for the dedicated Karpenter subnet"
  type        = string
  default     = "10.0.4.0/23"
}

variable "aks_node_resource_group" {
  description = "Name of the pre-created AKS node resource group (created by bootstrap)"
  type        = string
  default     = "rg-aks-nodes"
}

variable "aks_identity_id" {
  description = "ID of the user-assigned managed identity for AKS (created by bootstrap)"
  type        = string
}

variable "aks_cluster_name" {
  description = "Name of the AKS cluster"
  type        = string
  default     = "aks-cluster"
}

variable "aks_dns_prefix" {
  description = "DNS prefix for the AKS cluster"
  type        = string
  default     = "aks-cluster"
}

variable "aks_node_count" {
  description = "Number of nodes in the AKS cluster"
  type        = number
  default     = 2
}

variable "aks_vm_size" {
  description = "VM size for AKS nodes"
  type        = string
  default     = "Standard_D4s_v3"
}

variable "kubernetes_version" {
  description = "Kubernetes version for the AKS cluster"
  type        = string
  default     = "1.32"
}

variable "argocd_hostname" {
  description = "Public hostname for ArgoCD (e.g. argocd.yourdomain.dev) - must have a DNS A record pointing to the ingress public IP"
  type        = string
}

variable "spinnaker_hostname" {
  description = "Public hostname for Spinnaker UI (e.g. spinnaker.yourdomain.dev) - must have a DNS A record pointing to the ingress public IP"
  type        = string
}

variable "spinnaker_enabled" {
  description = "Enable Spinnaker resources and deployment"
  type        = bool
  default     = false
}

variable "in_cluster_resources_enabled" {
  description = "Enable Terraform-managed in-cluster resources (ArgoCD/Teleport/Kubernetes RBAC)"
  type        = bool
  default     = false
}

variable "letsencrypt_email" {
  description = "Email address for Let's Encrypt certificate notifications"
  type        = string
}

variable "admin_object_ids" {
  description = "Entra ID object IDs of additional admin users to add to aks-admins group (find yours in Azure portal → Entra ID → Users → your user → Object ID)"
  type        = list(string)
  default     = []
}

variable "teleport_hostname" {
  description = "Public hostname for Teleport proxy (e.g. teleport.bm-infra.dev)"
  type        = string
  default     = "teleport.bm-infra.dev"
}

variable "teleport_node_token" {
  description = "Join token for Teleport node agents"
  type        = string
  sensitive   = true
  default     = ""
}

variable "cloudflare_api_token" {
  description = "Cloudflare API token with Edit DNS permissions for bm-infra.dev"
  type        = string
  sensitive   = true
}

variable "cloudflare_zone_id" {
  description = "Cloudflare Zone ID for bm-infra.dev (found in Cloudflare dashboard Overview page)"
  type        = string
}

variable "allowed_ips" {
  description = "List of CIDR ranges allowed to access LoadBalancer services"
  type        = list(string)
  default     = ["5.204.135.144/32"]
}

variable "tags" {
  description = "Tags to apply to all resources"
  type        = map(string)
  default = {
    environment = "staging"
    project     = "spinnaker-platform"
    managed_by  = "terraform"
    owner       = "platform-team"
  }
}

variable "karpenter_kubelet_bootstrap_token" {
  description = "AKS kubelet bootstrap token for self-hosted Karpenter (format: <id>.<secret>)"
  type        = string
  sensitive   = true
  default     = ""
}

variable "karpenter_ssh_public_key" {
  description = "SSH public key used by Karpenter for provisioning AKS nodes"
  type        = string
  default     = ""
}

variable "karpenter_vnet_subnet_id" {
  description = "VNet subnet resource ID used by Karpenter"
  type        = string
  default     = ""
}

variable "karpenter_vnet_guid" {
  description = "VNet resource GUID used by Karpenter"
  type        = string
  default     = ""
}

variable "karpenter_node_identities" {
  description = "Node identity resource IDs used by Karpenter"
  type        = string
  default     = ""
}

variable "karpenter_network_plugin" {
  description = "AKS network plugin for Karpenter"
  type        = string
  default     = ""
}

variable "karpenter_network_plugin_mode" {
  description = "AKS network plugin mode for Karpenter"
  type        = string
  default     = ""
}

variable "karpenter_network_policy" {
  description = "AKS network policy for Karpenter"
  type        = string
  default     = ""
}

variable "velero_blob_container_name" {
  description = "Azure Blob container name for Velero backups"
  type        = string
  default     = "velero"
}

variable "velero_backup_schedule" {
  description = "Cron schedule for default Velero backup"
  type        = string
  default     = "0 2 * * *"
}

variable "velero_backup_ttl" {
  description = "Retention TTL for default Velero backup schedule"
  type        = string
  default     = "168h"
}

variable "datadog_enabled" {
  description = "Enable Datadog monitoring via Datadog Operator"
  type        = bool
  default     = false
}

variable "datadog_api_key" {
  description = "Datadog API key"
  type        = string
  sensitive   = true
  default     = ""
}

variable "datadog_site" {
  description = "Datadog site (for example datadoghq.com or datadoghq.eu)"
  type        = string
  default     = "datadoghq.com"
}
