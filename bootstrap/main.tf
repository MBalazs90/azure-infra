terraform {
  required_version = ">= 1.6.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 2.0"
    }
  }

  backend "azurerm" {
    resource_group_name  = "rg-terraform-state"
    storage_account_name = "tfstatew27h0c4b"
    container_name       = "tfstate"
    key                  = "bootstrap.terraform.tfstate"
  }
}

provider "azurerm" {
  features {}
}

provider "azuread" {}

data "azurerm_client_config" "current" {}

resource "azurerm_resource_group" "main" {
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

resource "azurerm_virtual_network" "main" {
  name                = var.vnet_name
  address_space       = [var.vnet_address_space]
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = var.tags
}

resource "azurerm_subnet" "subnet1" {
  name                 = var.subnet1_name
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = [var.subnet1_address_prefix]
}

resource "azurerm_subnet" "subnet2" {
  name                 = var.subnet2_name
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = [var.subnet2_address_prefix]
}

# NSG for runner subnet - blocks all inbound, allows all outbound
resource "azurerm_network_security_group" "runner" {
  name                = "nsg-runner"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = var.tags

  security_rule {
    name                       = "deny-all-inbound"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "runner" {
  subnet_id                 = azurerm_subnet.subnet2.id
  network_security_group_id = azurerm_network_security_group.runner.id
}

resource "azurerm_public_ip" "runner" {
  name                = "pip-runner"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_network_interface" "runner" {
  name                = "nic-runner"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = var.tags

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.subnet2.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.runner.id
  }
}

resource "azurerm_linux_virtual_machine" "runner" {
  name                            = "vm-github-runner"
  location                        = azurerm_resource_group.main.location
  resource_group_name             = azurerm_resource_group.main.name
  size                            = var.runner_vm_size
  admin_username                  = "adminuser"
  disable_password_authentication = true
  tags                            = var.tags

  network_interface_ids = [azurerm_network_interface.runner.id]

  admin_ssh_key {
    username   = "adminuser"
    public_key = var.runner_ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  identity {
    type = "SystemAssigned"
  }

  custom_data = base64encode(templatefile("${path.module}/../scripts/runner-init.sh", {
    github_repo_url = var.github_repo_url
    github_token    = var.github_token
    runner_name     = "azure-runner-${var.tags["environment"]}"
  }))
}

# Activate Azure AD directory roles (required before assignment)
resource "azuread_directory_role" "application_administrator" {
  template_id = "9b895d92-2cd3-44c7-9d02-a6ac2d5ea5c3"
}

resource "azuread_directory_role" "groups_administrator" {
  template_id = "fdd7a751-b60b-444a-984c-02652fe8fa1c"
}

# Assign Application Administrator to runner MSI — required to create/manage
# Azure AD app registrations, service principals, and credentials (teleport, argocd)
resource "azuread_directory_role_assignment" "runner_application_admin" {
  role_id             = azuread_directory_role.application_administrator.template_id
  principal_object_id = azurerm_linux_virtual_machine.runner.identity[0].principal_id
}

# Assign Groups Administrator to runner MSI — required to create/manage
# Azure AD security groups (aks-admins, aks-developers, aks-viewers)
resource "azuread_directory_role_assignment" "runner_groups_admin" {
  role_id             = azuread_directory_role.groups_administrator.template_id
  principal_object_id = azurerm_linux_virtual_machine.runner.identity[0].principal_id
}

# User-assigned managed identity for AKS - pre-created so we can pre-assign
# roles without needing User Access Administrator at deploy time
resource "azurerm_user_assigned_identity" "aks" {
  name                = "identity-aks"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = var.tags
}


# Pre-assign Network Contributor to AKS identity on subnet1
# Required for Azure CNI networking - avoids User Access Administrator on runner
resource "azurerm_role_assignment" "aks_network_contributor" {
  scope                = azurerm_subnet.subnet1.id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}

# Contributor on main RG for AKS identity — required for cloud-controller-manager
# to create LoadBalancers and use pre-created public IPs (pip-nginx-ingress, pip-teleport)
resource "azurerm_role_assignment" "aks_contributor_main_rg" {
  scope                = azurerm_resource_group.main.id
  role_definition_name = "Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}

# Contributor on main resource group - create/manage AKS cluster resource
resource "azurerm_role_assignment" "runner_contributor_main" {
  scope                = azurerm_resource_group.main.id
  role_definition_name = "Contributor"
  principal_id         = azurerm_linux_virtual_machine.runner.identity[0].principal_id
}

# Managed Identity Operator on main resource group - allows runner to assign
# the pre-created AKS identity to the cluster (no User Access Administrator needed)
resource "azurerm_role_assignment" "runner_managed_identity_operator" {
  scope                = azurerm_resource_group.main.id
  role_definition_name = "Managed Identity Operator"
  principal_id         = azurerm_linux_virtual_machine.runner.identity[0].principal_id
}

# Storage Blob Data Contributor on Terraform state storage account
# Required for terraform init to access remote state via AAD auth (no listKeys needed)
resource "azurerm_role_assignment" "runner_state_storage" {
  scope                = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/rg-terraform-state/providers/Microsoft.Storage/storageAccounts/tfstatew27h0c4b"
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_linux_virtual_machine.runner.identity[0].principal_id
}

# Pre-create node resource group so we can assign roles before AKS uses it
resource "azurerm_resource_group" "aks_nodes" {
  name     = var.aks_node_resource_group
  location = azurerm_resource_group.main.location
  tags     = var.tags

  lifecycle {
    ignore_changes = [managed_by, tags]
  }
}

# Runner needs Contributor on node RG to manage VMSS extensions
resource "azurerm_role_assignment" "runner_contributor_aks_nodes" {
  scope                = azurerm_resource_group.aks_nodes.id
  role_definition_name = "Contributor"
  principal_id         = azurerm_linux_virtual_machine.runner.identity[0].principal_id
}

# AKS identity needs Contributor on node RG (normally auto-granted when AKS creates the RG)
resource "azurerm_role_assignment" "aks_contributor_aks_nodes" {
  scope                = azurerm_resource_group.aks_nodes.id
  role_definition_name = "Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}
