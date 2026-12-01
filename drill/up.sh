#!/usr/bin/env bash
# Create the kind cluster, build the image, deploy the stack.
set -euo pipefail
cd "$(dirname "$0")/.."
kind get clusters | grep -qx paygate || kind create cluster --config deploy/kind.yaml
docker build -q -t paygate:dev .
# Pull third-party images once on the host and load them, so the nodes never
# pull from Docker Hub themselves (anonymous pulls get rate-limited).
for img in motoserver/moto:5.2.5 amazon/aws-cli:2.27.0; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null
done
kind load docker-image paygate:dev motoserver/moto:5.2.5 amazon/aws-cli:2.27.0 --name paygate
kubectl config use-context kind-paygate >/dev/null
kubectl apply -f deploy/k8s/base.yaml >/dev/null
kubectl -n paygate rollout status deploy/moto --timeout=180s >/dev/null
kubectl -n paygate delete job create-table --ignore-not-found >/dev/null
kubectl apply -f deploy/k8s/table-job.yaml >/dev/null
kubectl -n paygate wait --for=condition=complete job/create-table --timeout=180s >/dev/null
kubectl apply -f deploy/k8s/gateway.yaml >/dev/null
kubectl -n paygate rollout restart deploy/gateway deploy/acquirer >/dev/null
kubectl -n paygate rollout status deploy/gateway --timeout=180s >/dev/null
kubectl -n paygate rollout status deploy/acquirer --timeout=180s >/dev/null
echo "stack up"
