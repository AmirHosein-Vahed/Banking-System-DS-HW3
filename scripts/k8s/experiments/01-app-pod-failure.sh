#!/usr/bin/env bash
# Experiment 1: Application Pod Failure
# Deletes a shard-a Pod under active read/write load, confirms surviving replicas keep
# serving requests, Kubernetes recreates the Pod, and DB balances + money conservation hold.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

init_experiment "01-app-pod-failure"
wait_gateway_ready

ACCOUNT="A0101"
INITIAL_TOTAL="$(total_money)"
INITIAL_BAL="$(account_balance_db "${ACCOUNT}")"
echo "Initial DB state: total=${INITIAL_TOTAL}, ${ACCOUNT}=${INITIAL_BAL}"

VICTIM_POD="$(kubectl -n "${K8S_NAMESPACE}" get pods -l app=shard-a -o jsonpath='{.items[0].metadata.name}')"
echo "Starting 60 concurrent deposits of 1 on ${ACCOUNT} while deleting Pod ${VICTIM_POD}..."

npx tsx scripts/load.ts \
  --url "${GATEWAY_URL}" \
  --action deposit \
  --account "${ACCOUNT}" \
  --amount 1 \
  --count 60 \
  --concurrency 10 > "${ARTIFACT_DIR}/load.json" &
LOAD_PID=$!

sleep 1
echo "Injecting failure: kubectl delete pod ${VICTIM_POD} --grace-period=0 --force"
kubectl -n "${K8S_NAMESPACE}" delete pod "${VICTIM_POD}" --grace-period=0 --force

wait "${LOAD_PID}"
cat "${ARTIFACT_DIR}/load.json"

echo "Waiting for Kubernetes to self-heal shard-a Deployment..."
kubectl -n "${K8S_NAMESPACE}" rollout status deployment/shard-a --timeout=120s
kubectl -n "${K8S_NAMESPACE}" get pods -l app=shard-a -o wide

SUCCEEDED="$(node -e "const r = require('./${ARTIFACT_DIR}/load.json'); console.log(r.statuses['200'] || 0);")"
FINAL_BAL="$(account_balance_db "${ACCOUNT}")"
FINAL_TOTAL="$(total_money)"

echo "Post-failure DB state: succeeded=${SUCCEEDED}, ${ACCOUNT}=${FINAL_BAL}, total=${FINAL_TOTAL}"
assert_eq "at least 1 request succeeded during Pod kill" "$([[ "${SUCCEEDED}" -gt 0 ]] && echo yes || echo no)" "yes"
assert_eq "DB balance matches exact succeeded deposits" "${FINAL_BAL}" "$((INITIAL_BAL + SUCCEEDED))"
assert_eq "Total money matches initial + succeeded deposits" "${FINAL_TOTAL}" "$((INITIAL_TOTAL + SUCCEEDED))"

EXPECTED_TOTAL="${FINAL_TOTAL}" bash scripts/k8s/verify-state.sh
echo "PASS: Experiment 1 (Application Pod Failure) succeeded."
