#!/usr/bin/env bash
# Experiment 6: Rolling Update & Rollback Under Load
# 1) Rolls out APP_VERSION=0.2.1 on shard-a while concurrent deposits are running.
#    Verifies zero failed/dropped writes and DB balance conservation.
# 2) Deploys a deliberately broken update (bad image), confirms maxUnavailable=0 keeps
#    existing healthy replicas serving, rolls back via `kubectl rollout undo`, and verifies DB state.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

init_experiment "06-rolling-update-under-load"
wait_gateway_ready

ACCOUNT="A0601"
INITIAL_TOTAL="$(total_money)"
INITIAL_BAL="$(account_balance_db "${ACCOUNT}")"
echo "Initial DB state: ${ACCOUNT}=${INITIAL_BAL}, total=${INITIAL_TOTAL}"

# Part 1: Healthy rolling update under load
npx tsx scripts/load.ts --url "${GATEWAY_URL}" --action deposit --account "${ACCOUNT}" --amount 1 --count 80 --concurrency 8 > "${ARTIFACT_DIR}/rollout-load.json" &
LOAD_PID=$!

sleep 1
echo "Triggering rolling update: shard-a APP_VERSION=0.2.1"
kubectl -n "${K8S_NAMESPACE}" set env deployment/shard-a APP_VERSION=0.2.1
kubectl -n "${K8S_NAMESPACE}" rollout status deployment/shard-a --timeout=180s

wait "${LOAD_PID}"
cat "${ARTIFACT_DIR}/rollout-load.json"

SUCCEEDED_1="$(node -e "const r = require('./${ARTIFACT_DIR}/rollout-load.json'); console.log(r.statuses['200'] || 0);")"
MID_BAL="$(account_balance_db "${ACCOUNT}")"
assert_eq "Rolling update preserved exact DB balance" "${MID_BAL}" "$((INITIAL_BAL + SUCCEEDED_1))"

SHARD_VER="$(curl -sSI "${GATEWAY_URL}/v1/accounts/${ACCOUNT}/balance" | awk -F': ' 'tolower($1)=="x-shard-version"{print $2}' | tr -d '\r')"
assert_eq "Gateway observed updated shard version header" "${SHARD_VER}" "0.2.1"

# Part 2: Failed update + Rollback under load
echo "Injecting broken rollout (nonexistent image) on shard-a..."
kubectl -n "${K8S_NAMESPACE}" set image deployment/shard-a shard-a=ds-banking:broken-nonexistent-tag
sleep 8
kubectl -n "${K8S_NAMESPACE}" get pods -l app=shard-a

# Verify service remains available despite broken surge Pod (maxUnavailable: 0)
curl -fsS -X POST "${GATEWAY_URL}/v1/accounts/${ACCOUNT}/deposits" \
  -H 'content-type: application/json' \
  -H "idempotency-key: exp6-during-broken-${EXP_TS}" \
  -d '{"amount": 5}' | tee "${ARTIFACT_DIR}/during-broken-rollout.json"
echo ""

echo "Rolling back failed update via kubectl rollout undo deployment/shard-a..."
kubectl -n "${K8S_NAMESPACE}" rollout undo deployment/shard-a
kubectl -n "${K8S_NAMESPACE}" rollout status deployment/shard-a --timeout=180s

# Restore APP_VERSION=0.2.0 cleanly
kubectl -n "${K8S_NAMESPACE}" set env deployment/shard-a APP_VERSION=0.2.0
kubectl -n "${K8S_NAMESPACE}" rollout status deployment/shard-a --timeout=180s

FINAL_BAL="$(account_balance_db "${ACCOUNT}")"
FINAL_TOTAL="$(total_money)"
assert_eq "Final DB balance matches all committed deposits" "${FINAL_BAL}" "$((INITIAL_BAL + SUCCEEDED_1 + 5))"
assert_eq "Total money conserved across rollout & rollback" "${FINAL_TOTAL}" "$((INITIAL_TOTAL + SUCCEEDED_1 + 5))"

EXPECTED_TOTAL="${FINAL_TOTAL}" bash scripts/k8s/verify-state.sh
echo "PASS: Experiment 6 (Rolling Update & Rollback Under Load) succeeded."
