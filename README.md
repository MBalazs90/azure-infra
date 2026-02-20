# Azure Platform Terraform

Terraform repo for deploying and operating a production-style platform on Azure.

## What this stack deploys

- AKS cluster with Azure CNI
- Ingress NGINX + cert-manager
- Kyverno
- Karpenter (self-hosted on AKS)
- Velero backups
- Datadog monitoring (Operator)
- ArgoCD
- Spinnaker (with Azure AD OAuth2)
- Teleport cluster
- Cloudflare DNS records for public endpoints
- Azure AD groups/apps and Kubernetes RBAC bindings

## Main capabilities

- End-to-end platform provisioning from Terraform
- Secure identity integration (Azure AD + app registrations + group-based RBAC)
- TLS automation using cert-manager and Cloudflare DNS challenge
- GitHub Actions automation for plan/apply/destroy/recovery flows
- GitHub Actions automation for plan/apply/destroy/recovery flows with ArgoCD bootstrap
- Operational guardrails for common drift, stale locks, and state adoption scenarios
- Starter Kyverno policies in Audit mode (tags, resources, pod hardening, approved registries)
- Karpenter controller with Azure workload identity and RBAC on node resource group
- Default Karpenter `AKSNodeClass` + `NodePool` pinned to `Standard_D4s_v3`
- Additional Karpenter `spot` NodePool (`Standard_D4s_v3`) for interruptible workloads
- Dedicated `subnet-karpenter` subnet for Karpenter-provisioned nodes
- Velero scheduled backups to Azure Blob Storage (AAD workload identity)
- Datadog Operator + DatadogAgent CR deployment (optional toggle)

Note: Role assignments for Karpenter identity may need to be granted out-of-band
if your Terraform runner identity cannot assign Azure RBAC on the node resource group.
Ensure `id-karpenter` has at least Reader on subscription, Contributor on `rg-aks-nodes`,
and Network Contributor on the AKS node subnet.
For Velero, grant `Storage Blob Data Contributor` on the Velero storage account to
the `id-velero` identity out-of-band when runner IAM is restricted.
Datadog deployment is controlled with `datadog_enabled`; set `datadog_api_key`
and (optionally) `datadog_site` to activate it.

Secrets policy:

- Do not store secret values in Git or Helm values.
- Runtime secrets are sourced from Azure Key Vault via External Secrets Operator.
- CI seeds required Key Vault secrets from GitHub secrets.

## Repo layout

- `main.tf` - main infrastructure and platform resources
- `rbac.tf` - Azure AD + Kubernetes RBAC mapping
- `variables.tf` - configurable inputs
- `outputs.tf` - useful outputs
- `charts/` - local Helm charts (Kyverno and Karpenter config)
- `bootstrap/` - bootstrap layer (network/runner/foundation)
- `.github/workflows/` - CI/CD workflows

## Workflows available

- `terraform.yml` - main plan/apply pipeline
- `destroy.yml` - destroy infrastructure
- `terraform-force-unlock.yml` - unlock stuck Terraform state
- `spinnaker-apply.yml` - targeted Spinnaker apply flow
- `spinnaker-reset.yml` - Spinnaker recovery/reset flow
- `secret-scan.yml` - gitleaks secret scanning on PRs/pushes

`terraform.yml` now also:

- recovers stale Terraform state blob leases
- adopts/imports existing in-cluster resources when needed
- seeds Key Vault runtime secrets from GitHub secrets
- bootstraps ArgoCD root app and reconciles Karpenter runtime values

Required GitHub secrets for `terraform.yml`:

- `ARGOCD_REPO_SSH_PRIVATE_KEY`
- `CLOUDFLARE_API_TOKEN`
- `DATADOG_API_KEY` (when `DATADOG_ENABLED=true`)
- `KARPENTER_KUBELET_BOOTSTRAP_TOKEN` (recommended for deterministic restore)

## Local secret guard

This repo includes pre-commit gitleaks checks via `.pre-commit-config.yaml`.

```bash
pip install pre-commit
pre-commit install
```

## Typical usage

```bash
terraform init
terraform plan
terraform apply
```

For CI-driven operations, trigger the workflows from GitHub Actions (or `gh workflow run ...`).
