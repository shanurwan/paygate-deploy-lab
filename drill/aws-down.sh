#!/usr/bin/env bash
# Remove everything the sandbox created (the KMS key waits its 7-day deletion window).
set -euo pipefail
cd "$(dirname "$0")/.."
export TF_VAR_region=${AWS_REGION:-ap-southeast-2}
export TF_VAR_operator_cidr="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')/32"
terraform -chdir=infra/live/sandbox destroy -input=false -auto-approve -var image=pending
