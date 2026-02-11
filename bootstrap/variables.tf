variable "resource_group_name" {
  description = "Name of the resource group"
  type        = string
  default     = "rg-network"
}

variable "location" {
  description = "Azure region for resources"
  type        = string
  default     = "East US"
}

variable "vnet_name" {
  description = "Name of the virtual network"
  type        = string
  default     = "vnet-main"
}

variable "vnet_address_space" {
  description = "Address space for the virtual network"
  type        = string
  default     = "10.0.0.0/16"
}

variable "subnet1_name" {
  description = "Name of the first subnet (used by AKS)"
  type        = string
  default     = "subnet-1"
}

variable "subnet1_address_prefix" {
  description = "Address prefix for the first subnet"
  type        = string
  default     = "10.0.1.0/24"
}

variable "subnet2_name" {
  description = "Name of the second subnet (used by runner)"
  type        = string
  default     = "subnet-2"
}

variable "subnet2_address_prefix" {
  description = "Address prefix for the second subnet"
  type        = string
  default     = "10.0.2.0/24"
}

variable "runner_vm_size" {
  description = "VM size for the GitHub Actions self-hosted runner"
  type        = string
  default     = "Standard_D2s_v3"
}

variable "runner_ssh_public_key" {
  description = "SSH public key for the runner VM admin user"
  type        = string
  sensitive   = true
}

variable "github_repo_url" {
  description = "GitHub repository URL to register the runner (e.g. https://github.com/org/repo)"
  type        = string
}

variable "github_token" {
  description = "GitHub PAT with Administration (read/write) permission on the repo — used to auto-fetch registration tokens at startup"
  type        = string
  sensitive   = true
}

variable "aks_node_resource_group" {
  description = "Name of the pre-created AKS node resource group"
  type        = string
  default     = "rg-aks-nodes"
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
