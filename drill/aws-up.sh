#!/usr/bin/env bash
# Stand up the sandbox on real AWS: registry first, then the image, then the rest.
#   AWS_PROFILE=... drill/aws-up.sh
# Optional: TF_VAR_alarm_email=you@example.com for the budget alert.
set -euo pipefail
cd "$(dirname "$0")/.."
root=infra/live/sandbox
export TF_VAR_region=${AWS_REGION:-ap-southeast-2}
export TF_VAR_operator_cidr="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')/32"
mkdir -p results/raw

terraform -chdir=$root init -input=false >/dev/null
terraform -chdir=$root apply -input=false -auto-approve \
  -target=aws_ecr_repository.gateway -var image=pending >/dev/null

repo=$(terraform -chdir=$root output -raw ecr_repository_url)
aws ecr get-login-password --region "$TF_VAR_region" | docker login --username AWS --password-stdin "${repo%%/*}" >/dev/null
tag=$(git describe --always --dirty 2>/dev/null || echo dev)-$(date +%Y%m%d%H%M%S)
docker buildx build --platform linux/arm64 --provenance=false -t "$repo:$tag" --push .
digest=$(aws ecr describe-images --region "$TF_VAR_region" --repository-name "${repo#*/}" \
  --image-ids imageTag="$tag" --query 'imageDetails[0].imageDigest' --output text)
echo "$repo@$digest" > results/raw/sandbox-image

terraform -chdir=$root apply -input=false -auto-approve -var image="$repo@$digest"
terraform -chdir=$root output -raw ca_pem > results/raw/sandbox-ca.pem

cluster=$(terraform -chdir=$root output -raw cluster)
aws ecs wait services-stable --region "$TF_VAR_region" --cluster "$cluster" \
  --services "$(terraform -chdir=$root output -raw service)" "$(terraform -chdir=$root output -raw acquirer_service)"
echo "sandbox up: wss://$(terraform -chdir=$root output -raw nlb_dns_name)/v1/ws"
