#!/usr/bin/env bash
# One deploy drill: put load on the gateway, roll it twice, record the outcome.
#   drill/run.sh NAME DRAIN(on|off) CLIENT(legacy|resilient) [TERMINALS] [SECONDS]
# Rolling restarts happen at 30 s and 90 s into the run (a normal deploy each).
set -euo pipefail
name=$1 drain=$2 client=$3 terminals=${4:-200} secs=${5:-150}
ns=paygate
grace=30; [ "$drain" = on ] && grace=60
out=results/raw; mkdir -p "$out"

kubectl -n $ns patch deploy gateway -p "{\"spec\":{\"template\":{\"spec\":{\"terminationGracePeriodSeconds\":$grace,
  \"containers\":[{\"name\":\"gateway\",\"env\":[{\"name\":\"DRAIN\",\"value\":\"$drain\"}]}]}}}}" >/dev/null
kubectl -n $ns rollout status deploy/gateway --timeout=300s >/dev/null
kubectl -n $ns wait --for=delete pod -l app=gateway --field-selector=status.phase!=Running --timeout=120s >/dev/null 2>&1 || true
sleep 5

kubectl -n $ns delete job loadgen --ignore-not-found --wait >/dev/null
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: batch/v1
kind: Job
metadata: {name: loadgen, namespace: $ns}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: loadgen
          image: paygate:dev
          imagePullPolicy: Never
          command: [/usr/local/bin/loadgen]
          args: [--client=$client, --terminals=$terminals, --duration=${secs}s]
YAML
kubectl -n $ns wait --for=condition=Ready pod -l job-name=loadgen --timeout=60s >/dev/null
t0=$(date +%s)
events=()
for at in 30 90; do
  while [ $(( $(date +%s) - t0 )) -lt $at ]; do sleep 1; done
  events+=("restart@$(( $(date +%s) - t0 ))s")
  kubectl -n $ns rollout restart deploy/gateway >/dev/null
  kubectl -n $ns rollout status deploy/gateway --timeout=300s >/dev/null
  events+=("rolled@$(( $(date +%s) - t0 ))s")
done
kubectl -n $ns wait --for=condition=complete job/loadgen --timeout=$(( secs + 180 ))s >/dev/null
kubectl -n $ns logs job/loadgen > "$out/$name.json"
echo "{\"name\":\"$name\",\"drain\":\"$drain\",\"client\":\"$client\",\"events\":\"${events[*]}\"}" > "$out/$name.meta.json"
python3 drill/summary.py "$out/$name.json" "$name"
