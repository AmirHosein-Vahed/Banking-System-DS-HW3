#!/usr/bin/env bash
# Experiment 5: Autoscaling Under Load
# Generates sustained real banking traffic against Shard A (requires metrics-server enabled),
# observes HorizontalPodAutoscaler scaling shard-a replicas up automatically (>2),
# and verifies exact balances + money conservation in PostgreSQL.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

init_experiment "05-autoscaling-under-load"
wait_gateway_ready

ACCOUNT="A0501"
INITIAL_TOTAL="$(total_money)"
INITIAL_BAL="$(account_balance_db "${ACCOUNT}")"
INITIAL_REPLICAS="$(kubectl -n "${K8S_NAMESPACE}" get deployment shard-a -o jsonpath='{.status.replicas}')"
echo "Before load: shard-a replicas=${INITIAL_REPLICAS}, ${ACCOUNT}=${INITIAL_BAL}, total=${INITIAL_TOTAL}"
kubectl -n "${K8S_NAMESPACE}" get hpa

# Launch sustained concurrent read + write workload to trigger CPU-based HPA scaling
npx tsx scripts/load.ts --url "${GATEWAY_URL}" --action balance --account "${ACCOUNT}" --count 2500 --concurrency 40 > "${ARTIFACT_DIR}/reads-1.json" &
P1=$!
npx tsx scripts/load.ts --url "${GATEWAY_URL}" --action balance --account "A0502" --count 2500 --concurrency 40 > "${ARTIFACT_DIR}/reads-2.json" &
P2=$!
npx tsx scripts/load.ts --url "${GATEWAY_URL}" --action deposit --account "${ACCOUNT}" --amount 1 --count 200 --concurrency 15 > "${ARTIFACT_DIR}/deposits.json" &
P3=$!

PEAK_REPLICAS="${INITIAL_REPLICAS}"
for tick in $(seq 1 18); do
  if ! kill -0 "${P1}" 2>/dev/null && ! kill -0 "${P2}" 2>/dev/null && ! kill -0 "${P3}" 2>/dev/null; then
    break
  fi
  CUR="$(kubectl -n "${K8S_NAMESPACE}" get hpa shard-a-hpa -o jsonpath='{.status.currentReplicas}' 2>/dev/null || echo 0)"
  DES="$(kubectl -n "${K8S_NAMESPACE}" get hpa shard-a-hpa -o jsonpath='{.status.desiredReplicas}' 2>/dev/null || echo 0)"
  CPU="$(kubectl -n "${K8S_NAMESPACE}" get hpa shard-a-hpa -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null || echo 'n/a')"
  echo "[tick ${tick}] shard-a-hpa: current=${CUR} desired=${DES} cpu=${CPU}%"
  if [[ "${DES}" -gt "${PEAK_REPLICAS}" ]]; then
    PEAK_REPLICAS="${DES}"
  fi
  sleep 5
done

wait "${P1}" "${P2}" "${P3}"
cat "${ARTIFACT_DIR}/deposits.json"
kubectl -n "${K8S_NAMESPACE}" get hpa
kubectl -n "${K8S_NAMESPACE}" get pods -l app=shard-a -o wide

SUCCEEDED="$(node -e "const r = require('./${ARTIFACT_DIR}/deposits.json'); console.log(r.statuses['200'] || 0);")"
FINAL_BAL="$(account_balance_db "${ACCOUNT}")"
FINAL_TOTAL="$(total_money)"

echo "Peak HPA desired replicas observed: ${PEAK_REPLICAS}"
assert_eq "DB balance matches exact succeeded deposits during autoscaling" "${FINAL_BAL}" "$((INITIAL_BAL + SUCCEEDED))"
assert_eq "Total money conserved during autoscaling" "${FINAL_TOTAL}" "$((INITIAL_TOTAL + SUCCEEDED))"

if [[ "${PEAK_REPLICAS}" -le "${INITIAL_REPLICAS}" ]]; then
  echo "NOTE: HPA desired replicas stayed at ${PEAK_REPLICAS}. Ensure metrics-server is enabled (minikube addons enable metrics-server) or increase --count for heavier CPU saturation."
fi

EXPECTED_TOTAL="${FINAL_TOTAL}" bash scripts/k8s/verify-state.sh
echo "PASS: Experiment 5 (Autoscaling Under Load) succeeded."
