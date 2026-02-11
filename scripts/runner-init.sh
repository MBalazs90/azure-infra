#!/bin/bash
set -e

# Variables passed from Terraform templatefile
GITHUB_REPO_URL="${github_repo_url}"
GITHUB_TOKEN="${github_token}"
RUNNER_NAME="${runner_name}"

echo "=== Starting GitHub Actions Runner Setup ==="

# Update system
apt-get update -y
apt-get upgrade -y
apt-get install -y curl unzip jq apt-transport-https ca-certificates gnupg lsb-release

# Install Node.js 20 (required by GitHub Actions JS-based actions)
curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
apt-get install -y nodejs

# Install Azure CLI
curl -sL https://aka.ms/InstallAzureCLIDeb | bash

# Install Terraform
TERRAFORM_VERSION="1.6.6"
curl -sLo /tmp/terraform.zip "https://releases.hashicorp.com/terraform/$${TERRAFORM_VERSION}/terraform_$${TERRAFORM_VERSION}_linux_amd64.zip"
unzip -o /tmp/terraform.zip -d /usr/local/bin/
chmod +x /usr/local/bin/terraform

# Install kubectl (pinned to match AKS kubernetes version)
KUBECTL_VERSION="v1.30.0"
curl -sLo /usr/local/bin/kubectl "https://dl.k8s.io/release/$${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
chmod +x /usr/local/bin/kubectl

# Install Docker
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null
apt-get update -y
apt-get install -y docker-ce docker-ce-cli containerd.io

# Install GitHub Actions Runner (pinned version)
RUNNER_VERSION="2.321.0"
mkdir -p /home/adminuser/actions-runner
cd /home/adminuser/actions-runner
curl -sLo runner.tar.gz "https://github.com/actions/runner/releases/download/v$${RUNNER_VERSION}/actions-runner-linux-x64-$${RUNNER_VERSION}.tar.gz"
tar xzf runner.tar.gz
chown -R adminuser:adminuser /home/adminuser/actions-runner

# Add adminuser to docker group
usermod -aG docker adminuser

# Register and start the runner
sudo -u adminuser ./config.sh \
  --url "$GITHUB_REPO_URL" \
  --token "$GITHUB_TOKEN" \
  --name "$RUNNER_NAME" \
  --labels "azure,self-hosted,linux" \
  --unattended \
  --replace

# Install as a service
./svc.sh install adminuser
./svc.sh start

echo "=== GitHub Actions Runner Setup Complete ==="
