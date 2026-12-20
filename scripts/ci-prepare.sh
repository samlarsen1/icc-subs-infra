#!/usr/bin/env bash
# Run by the shared guardrails workflow before pre-commit: installs terraform and tflint.
set -euo pipefail
if ! command -v terraform >/dev/null; then
  curl -sSfL https://releases.hashicorp.com/terraform/1.9.8/terraform_1.9.8_linux_amd64.zip -o /tmp/terraform.zip
  sudo unzip -o -q /tmp/terraform.zip terraform -d /usr/local/bin
fi
curl -sSfL https://github.com/terraform-linters/tflint/releases/download/v0.54.0/tflint_linux_amd64.zip -o /tmp/tflint.zip
sudo unzip -o -q /tmp/tflint.zip -d /usr/local/bin
terraform version
tflint --version
