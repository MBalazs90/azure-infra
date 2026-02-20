# ArgoCD Addon Applications

This directory contains plain ArgoCD `Application` manifests for cluster add-ons.

- Terraform no longer manages these addon applications.
- Bootstrap once with `kubectl apply -f argocd/root-app.yaml`.
- ArgoCD then reconciles everything from Git.
- Replace `REPLACE_*` placeholders before enabling sync.
