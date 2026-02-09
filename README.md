# Azure Infrastructure with Terraform

This Terraform configuration deploys a basic Azure network infrastructure with an AKS (Azure Kubernetes Service) cluster in the East US region (one of the cheapest Azure regions).

## Infrastructure Components

- **Resource Group**: `rg-network`
- **Virtual Network**: `vnet-main` (10.0.0.0/16)
- **Subnets**:
  - `subnet-1` (10.0.1.0/24) - Used by AKS
  - `subnet-2` (10.0.2.0/24)
- **AKS Cluster**:
  - Name: `aks-cluster`
  - Node count: 2
  - VM size: Standard_B2s (2 vCPU, 4 GB RAM, Burstable)
  - Availability Zones: 1 and 2 (for high availability)
  - Network: Azure CNI
  - Service CIDR: 10.1.0.0/16

## Prerequisites

- [Terraform](https://www.terraform.io/downloads) installed
- [Azure CLI](https://docs.microsoft.com/en-us/cli/azure/install-azure-cli) installed
- Azure subscription with appropriate permissions
- Authenticated with Azure: `az login`

## Cost Estimate (East US Region)

- **AKS Nodes (Standard_B2s)**: ~$0.0416/hour per node (~$60/month for 2 nodes)
- **Load Balancer**: ~$0.025/hour (~$18/month)
- **Total**: ~$0.108/hour or ~$78/month

*Note: Using Standard_B2s (burstable VMs) in East US provides the lowest cost option. These VMs are suitable for development/testing workloads with variable CPU usage.*

## Deployment

1. **Initialize Terraform**:
   ```bash
   terraform init
   ```

2. **Review the plan**:
   ```bash
   terraform plan
   ```

3. **Apply the configuration**:
   ```bash
   terraform apply
   ```
   Type `yes` when prompted to confirm.

4. **Wait for completion** (takes 5-10 minutes for AKS cluster creation)

## Access AKS Cluster

### Method 1: Using Azure CLI (Recommended)

```bash
az aks get-credentials --resource-group rg-network --name aks-cluster
```

This automatically configures kubectl to use your AKS cluster.

### Method 2: Using Terraform Output

```bash
# Export kubeconfig to a file
terraform output -raw aks_kubeconfig > ~/.kube/config-aks

# Use the config file
export KUBECONFIG=~/.kube/config-aks
```

### Verify Access

```bash
kubectl get nodes
kubectl cluster-info
```

You should see 2 nodes in Ready state.

## Customization

You can customize the deployment by modifying values in `variables.tf` or by creating a `terraform.tfvars` file:

```hcl
location            = "East US"        # Or "West US 2", "South Central US"
aks_node_count      = 3
aks_vm_size         = "Standard_D4as_v7"
vnet_address_space  = "10.0.0.0/16"
```

## Outputs

After deployment, you can view the outputs:

```bash
terraform output                    # View all outputs
terraform output aks_cluster_name   # View specific output
terraform output -raw aks_kubeconfig  # View kubeconfig (sensitive)
```

## Clean Up

To destroy all resources and avoid ongoing charges:

```bash
terraform destroy
```

Type `yes` when prompted to confirm.

## Network Configuration

- **VNet CIDR**: 10.0.0.0/16 (your subnets)
- **Service CIDR**: 10.1.0.0/16 (Kubernetes services)
- **DNS Service IP**: 10.1.0.10 (Kubernetes internal DNS)
- **Docker Bridge CIDR**: 172.17.0.1/16 (Docker internal network)

## Files

- `main.tf` - Main infrastructure configuration
- `variables.tf` - Variable definitions with defaults
- `outputs.tf` - Output values
- `terraform.tfvars` - (Optional) Custom variable values
- `.gitignore` - Terraform-specific gitignore

## Troubleshooting

### VM Size Not Available
If you get an error about VM size not being available in your region, check available sizes:
```bash
az vm list-skus --location "East US" --output table
```

### CIDR Overlap Errors
Ensure service CIDR (10.1.0.0/16) doesn't overlap with VNet CIDR (10.0.0.0/16).

## Support

For issues related to:
- **Terraform**: [Terraform Documentation](https://www.terraform.io/docs)
- **Azure Provider**: [Azure Provider Documentation](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs)
- **AKS**: [AKS Documentation](https://docs.microsoft.com/en-us/azure/aks/)
