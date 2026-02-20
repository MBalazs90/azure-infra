# ArgoCD Addon Applications

This directory contains plain ArgoCD `Application` manifests for cluster add-ons.

- Terraform no longer manages these addon applications.
- Bootstrap is automated by `.github/workflows/terraform.yml` (or run `kubectl apply -f argocd/root-app.yaml` manually).
- ArgoCD then reconciles everything from Git.
- Do not commit secret values here; secrets are sourced from Key Vault via External Secrets.
- Keep non-secret runtime placeholders resolved for successful reconciliation.
