output "resource_group_name" {
  description = "Name of the resource group"
  value       = azurerm_resource_group.main.name
}

output "vnet_name" {
  description = "Name of the virtual network"
  value       = azurerm_virtual_network.main.name
}

output "subnet1_id" {
  description = "ID of the first subnet (for AKS)"
  value       = azurerm_subnet.subnet1.id
}

output "subnet2_id" {
  description = "ID of the second subnet (for runner)"
  value       = azurerm_subnet.subnet2.id
}

output "runner_public_ip" {
  description = "Public IP of the GitHub Actions runner VM"
  value       = azurerm_public_ip.runner.ip_address
}

output "runner_private_ip" {
  description = "Private IP of the GitHub Actions runner VM"
  value       = azurerm_network_interface.runner.private_ip_address
}

output "runner_identity_principal_id" {
  description = "Managed identity principal ID of the runner VM"
  value       = azurerm_linux_virtual_machine.runner.identity[0].principal_id
}

output "aks_node_resource_group" {
  description = "Name of the pre-created AKS node resource group"
  value       = azurerm_resource_group.aks_nodes.name
}

output "aks_identity_id" {
  description = "ID of the user-assigned managed identity for AKS"
  value       = azurerm_user_assigned_identity.aks.id
}

output "aks_identity_client_id" {
  description = "Client ID of the user-assigned managed identity for AKS"
  value       = azurerm_user_assigned_identity.aks.client_id
}
