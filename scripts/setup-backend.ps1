# Run this script ONCE before terraform init to create the remote state backend
# Usage: .\scripts\setup-backend.ps1

$RESOURCE_GROUP="rg-terraform-state"
$STORAGE_ACCOUNT="tfstate$(-join ((48..57) + (97..122) | Get-Random -Count 8 | % {[char]$_}))"
$CONTAINER="tfstate"
$LOCATION="eastus"

Write-Host "Creating resource group: $RESOURCE_GROUP"
az group create --name $RESOURCE_GROUP --location $LOCATION

Write-Host "Creating storage account: $STORAGE_ACCOUNT"
az storage account create `
  --name $STORAGE_ACCOUNT `
  --resource-group $RESOURCE_GROUP `
  --location $LOCATION `
  --sku Standard_LRS `
  --encryption-services blob `
  --min-tls-version TLS1_2 `
  --allow-blob-public-access false

Write-Host "Creating blob container: $CONTAINER"
az storage container create `
  --name $CONTAINER `
  --account-name $STORAGE_ACCOUNT `
  --auth-mode login

Write-Host ""
Write-Host "=========================================="
Write-Host "Backend setup complete!"
Write-Host "Add the following to your main.tf backend block:"
Write-Host ""
Write-Host "  backend `"azurerm`" {"
Write-Host "    resource_group_name  = `"$RESOURCE_GROUP`""
Write-Host "    storage_account_name = `"$STORAGE_ACCOUNT`""
Write-Host "    container_name       = `"$CONTAINER`""
Write-Host "    key                  = `"prod.terraform.tfstate`""
Write-Host "  }"
Write-Host "=========================================="
