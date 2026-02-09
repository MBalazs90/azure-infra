variable "resource_group_name" {
  description = "Name of the resource group"
  type        = string
  default     = "rg-network"
}

variable "location" {
  description = "Azure region for resources (East US is one of the cheapest)"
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
  description = "Name of the first subnet"
  type        = string
  default     = "subnet-1"
}

variable "subnet1_address_prefix" {
  description = "Address prefix for the first subnet"
  type        = string
  default     = "10.0.1.0/24"
}

variable "subnet2_name" {
  description = "Name of the second subnet"
  type        = string
  default     = "subnet-2"
}

variable "subnet2_address_prefix" {
  description = "Address prefix for the second subnet"
  type        = string
  default     = "10.0.2.0/24"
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
  description = "VM size for AKS nodes (Standard_B2s is cheapest)"
  type        = string
  default     = "Standard_B2s"
}
