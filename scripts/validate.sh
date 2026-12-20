#!/usr/bin/env bash
# Runs terraform validate in every environment, without touching any backend or account.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for env in "$root"/envs/*/; do
  echo "validate $(basename "$env")"
  terraform -chdir="$env" init -backend=false -input=false >/dev/null
  terraform -chdir="$env" validate
done
