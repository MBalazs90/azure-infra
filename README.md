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
  - VM size: Standard_D4as_v7 (4 vCPU, 16 GB RAM)
  - Total capacity: 8 vCPU, 32 GB RAM
  - Availability Zones: 1 and 2 (for high availability)
  - Network: Azure CNI
  - Service CIDR: 10.1.0.0/16
  - Suitable for: Spinnaker and similar workloads
- **ArgoCD**: Automatically installed for GitOps-based deployments

## Prerequisites

- [Terraform](https://www.terraform.io/downloads) installed
- [Azure CLI](https://docs.microsoft.com/en-us/cli/azure/install-azure-cli) installed
- Azure subscription with appropriate permissions
- Authenticated with Azure: `az login`

## Cost Estimate (East US Region)

- **AKS Nodes (Standard_D4as_v7)**: ~$0.192/hour per node (~$138/month for 2 nodes)
- **Load Balancer**: ~$0.025/hour (~$18/month)
- **Total**: ~$0.409/hour or ~$295/month (~$9.12/day)

*Note: Standard_D4as_v7 provides sufficient resources (8 vCPU, 32 GB RAM total) for running Spinnaker and similar continuous delivery platforms.*

## Deployment

1. **Set up remote state backend** (run once before first deploy):
   ```powershell
   .\scripts\setup-backend.ps1
   ```
   Copy the generated `storage_account_name` into the `backend "azurerm"` block in `main.tf`.

2. **Initialize Terraform**:
   ```bash
   terraform init
   ```

3. **Review the plan**:
   ```bash
   terraform plan
   ```

4. **Apply the configuration**:
   ```bash
   terraform apply
   ```
   Type `yes` when prompted to confirm.

5. **Wait for completion** (takes 5-10 minutes for AKS cluster creation)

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

## Access ArgoCD

ArgoCD is automatically installed during cluster creation.

### Get ArgoCD Admin Password

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d && echo
```

### Access ArgoCD UI

ArgoCD is exposed via LoadBalancer. Get the external IP:

```bash
kubectl get svc argocd-server -n argocd
```

Access ArgoCD at: `https://<EXTERNAL-IP>`
- Username: `admin`
- Password: (from command above)

Or use port-forwarding:
```bash
kubectl port-forward svc/argocd-server -n argocd 8080:443
# Access at: https://localhost:8080
```

## Deploy Spinnaker with ArgoCD

Once ArgoCD is ready, deploy Spinnaker:

### 1. Create Spinnaker Application manifest

Create `spinnaker-app.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: spinnaker
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://helmcharts.opsmx.com/
    chart: spinnaker
    targetRevision: 2.2.9
    helm:
      values: |
        halyard:
          spinnakerVersion: 1.32.0

        clouddriver:
          resources:
            requests:
              cpu: 500m
              memory: 2Gi
            limits:
              cpu: 1000m
              memory: 4Gi

        orca:
          resources:
            requests:
              cpu: 500m
              memory: 1Gi
            limits:
              cpu: 1000m
              memory: 2Gi

  destination:
    server: https://kubernetes.default.svc
    namespace: spinnaker

  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
    - CreateNamespace=true
```

### 2. Deploy Spinnaker

```bash
kubectl apply -f spinnaker-app.yaml
```

### 3. Monitor Deployment

```bash
# Watch ArgoCD sync
kubectl get application -n argocd

# Watch Spinnaker pods
kubectl get pods -n spinnaker -w
```

### 4. Access Spinnaker UI

```bash
kubectl port-forward svc/spin-deck -n spinnaker 9000:9000
# Access at: http://localhost:9000
```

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
