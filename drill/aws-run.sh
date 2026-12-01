#!/usr/bin/env bash
# One deploy drill on real ECS Fargate + NLB: terminals connect from this host
# over the internet, the service is redeployed twice under load, and the
# acquirer ledger counts what was charged.
#   drill/aws-run.sh NAME DRAIN(on|off) CLIENT(legacy|resilient) [TERMINALS] [SECONDS] [DEPLOY_AT...]
# A deploy on ECS behind an NLB takes minutes (new tasks start, old targets
# drain for the deregistration delay, then get SIGTERM), so runs are long:
# by default 660 s of new purchases with deploys at 60 s and 330 s.
set -euo pipefail
cd "$(dirname "$0")/.."
name=$1 drain=$2 client=$3 terminals=${4:-200} secs=${5:-660}
shift $(( $# < 5 ? $# : 5 ))
deploys=("${@:-60 330}"); read -r -a deploys <<< "${deploys[*]}"
root=infra/live/sandbox
tf() { terraform -chdir=$root output -raw "$1"; }
region=$(tf region) cluster=$(tf cluster) svc=$(tf service) acq=$(tf acquirer_service) nlb=$(tf nlb_dns_name)
export AWS_REGION=$region
out=results/raw; mkdir -p "$out" bin

# Terminals run here; build the load generator for this machine.
docker run --rm -v "$PWD:/src:z" -v paygate-gomod:/go/pkg/mod -w /src -e CGO_ENABLED=0 \
  golang:1.26 go build -o bin/loadgen ./cmd/loadgen

# Set DRAIN with a new task definition revision (itself a deploy, before the load starts).
cur=$(aws ecs describe-services --cluster "$cluster" --services "$svc" --query 'services[0].taskDefinition' --output text)
aws ecs describe-task-definition --task-definition "$cur" --query taskDefinition \
  | jq --arg d "$drain" '(.containerDefinitions[0].environment[] | select(.name == "DRAIN") | .value) = $d
      | del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities, .registeredAt, .registeredBy)' \
  > "$out/td-$name.json"
td=$(aws ecs register-task-definition --cli-input-json "file://$out/td-$name.json" --query taskDefinition.taskDefinitionArn --output text)
if [ "$td" != "$cur" ]; then
  aws ecs update-service --cluster "$cluster" --service "$svc" --task-definition "$td" >/dev/null
fi
aws ecs wait services-stable --cluster "$cluster" --services "$svc"

task=$(aws ecs list-tasks --cluster "$cluster" --service-name "$acq" --query 'taskArns[0]' --output text)
eni=$(aws ecs describe-tasks --cluster "$cluster" --tasks "$task" \
  --query "tasks[0].attachments[0].details[?name=='networkInterfaceId'].value" --output text)
acq_ip=$(aws ec2 describe-network-interfaces --network-interface-ids "$eni" \
  --query 'NetworkInterfaces[0].Association.PublicIp' --output text)

./bin/loadgen --gateway "https://$nlb" --acquirer "http://$acq_ip:8081" --ca "$out/sandbox-ca.pem" \
  --client "$client" --terminals "$terminals" --duration "${secs}s" > "$out/aws-$name.json" &
lg=$!
t0=$(date +%s)
events=()
for at in "${deploys[@]}"; do
  while [ $(( $(date +%s) - t0 )) -lt "$at" ]; do sleep 1; done
  events+=("deploy@$(( $(date +%s) - t0 ))s")
  aws ecs update-service --cluster "$cluster" --service "$svc" --force-new-deployment >/dev/null
  aws ecs wait services-stable --cluster "$cluster" --services "$svc"
  events+=("stable@$(( $(date +%s) - t0 ))s")
done
wait $lg

aws ecs describe-services --cluster "$cluster" --services "$svc" --query 'services[0].events[:40]' > "$out/aws-$name.ecs-events.json"
printf '{"name":"%s","platform":"ecs-fargate+nlb","region":"%s","drain":"%s","client":"%s","image":"%s","events":"%s"}\n' \
  "$name" "$region" "$drain" "$client" "$(cat "$out/sandbox-image")" "${events[*]}" > "$out/aws-$name.meta.json"
python3 drill/summary.py "$out/aws-$name.json" "aws-$name"
