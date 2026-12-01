#!/usr/bin/env bash
# Apply the whole stack to Moto (an AWS emulator), then prove every root is
# idempotent: a second plan must report no changes.
#   ./emulator.sh            # up + apply + idempotency check
#   ./emulator.sh down
#   MOTO_IMAGE=moto:dev ./emulator.sh   # against a local Moto build
set -euo pipefail
cd "$(dirname "$0")"
PORT=${MOTO_PORT:-5000}
export AWS_ENDPOINT_URL=http://localhost:$PORT
# S3 Control prefixes the account id to the host; nip.io resolves any <x>.127.0.0.1.nip.io to 127.0.0.1.
export AWS_ENDPOINT_URL_S3_CONTROL=http://127.0.0.1.nip.io:$PORT
export AWS_ACCESS_KEY_ID=testing AWS_SECRET_ACCESS_KEY=testing AWS_REGION=eu-central-1
export TF_IN_AUTOMATION=1 TF_INPUT=0
BUCKET=paygate-tfstate
VARS=(-var emulator=true)

if [ "${1:-}" = down ]; then docker rm -f paygate-moto >/dev/null 2>&1 || true; exit 0; fi

if ! curl -sf "$AWS_ENDPOINT_URL/moto-api/" >/dev/null; then
  docker rm -f paygate-moto >/dev/null 2>&1 || true
  docker run -d --name paygate-moto -p "$PORT:5000" -e MOTO_IAM_LOAD_MANAGED_POLICIES=true "${MOTO_IMAGE:-motoserver/moto:5.2.5}" >/dev/null
  for _ in $(seq 60); do curl -sf "$AWS_ENDPOINT_URL/moto-api/" >/dev/null && break; sleep 1; done
fi
# State bucket (bootstrap; in a real account this is created once, by hand or a bootstrap root)
curl -sf -X PUT "$AWS_ENDPOINT_URL/$BUCKET" -H "x-amz-bucket-region: $AWS_REGION" \
  -d "<CreateBucketConfiguration><LocationConstraint>$AWS_REGION</LocationConstraint></CreateBucketConfiguration>" >/dev/null || true

backend=(-backend-config="bucket=$BUCKET" -backend-config="region=$AWS_REGION" -backend-config="use_path_style=true")

run() { # root, extra args...
  local root=$1; shift
  echo "== $root $*"
  terraform -chdir="live/$root" init -reconfigure -upgrade=false "${backend[@]}" >/dev/null
  terraform -chdir="live/$root" apply -auto-approve "${VARS[@]}" "$@" | grep -E "^Apply complete|Error" || true
  terraform -chdir="live/$root" plan -out=idem.tfplan "${VARS[@]}" "$@" > "/tmp/paygate-plan-$root.txt" 2>&1     || { echo "   plan failed:"; tail -30 "/tmp/paygate-plan-$root.txt"; return 1; }
  python3 check_idempotent.py "live/$root" idem.tfplan
}

run org
run shared -var state_bucket=$BUCKET
for env in uat prod; do
  terraform -chdir=live/workload init -reconfigure "${backend[@]}" >/dev/null
  terraform -chdir=live/workload workspace select -or-create "$env" >/dev/null
  run workload -var state_bucket=$BUCKET -var-file="envs/$env.tfvars"
done
terraform -chdir=live/org output -json account_ids
