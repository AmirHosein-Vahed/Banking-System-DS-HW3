#!/usr/bin/env bash
# Experiment 4: Coordinator Interruption (2PC Crash Recovery)
# Scenario A: crash_after_prepare  -> coordinator crashes before writing decision -> must ABORT on recovery.
# Scenario B: crash_after_decision -> coordinator crashes after durable COMMIT_DECIDED -> must COMMIT on recovery.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

init_experiment "04-coordinator-interruption"
wait_gateway_ready

FROM="A0401"
TO="A1401"
INITIAL_TOTAL="$(total_money)"
BAL_FROM_0="$(account_balance_db "${FROM}")"
BAL_TO_0="$(account_balance_db "${TO}")"
echo "Initial state: ${FROM}=${BAL_FROM_0}, ${TO}=${BAL_TO_0}, total=${INITIAL_TOTAL}"

# --- Scenario A: crash_after_prepare (presumed abort) ---
echo "Scenario A: Injecting FAULTS=crash_after_prepare on coordinator Deployment..."
kubectl -n "${K8S_NAMESPACE}" set env deployment/coordinator FAULTS=crash_after_prepare
kubectl -n "${K8S_NAMESPACE}" rollout status deployment/coordinator --timeout=120s

KEY_A="exp4-crash-prepare-${EXP_TS}"
curl -sS -X POST "${GATEWAY_URL}/v1/transfers" \
  -H 'content-type: application/json' \
  -H "idempotency-key: ${KEY_A}" \
  -d "{\"from\":\"${FROM}\",\"to\":\"${TO}\",\"amount\":50}" > "${ARTIFACT_DIR}/scenario-a-response.json" || true
cat "${ARTIFACT_DIR}/scenario-a-response.json" || true
echo ""

echo "Clearing FAULTS on coordinator so Kubernetes restarts and recovers..."
kubectl -n "${K8S_NAMESPACE}" set env deployment/coordinator FAULTS=""
kubectl -n "${K8S_NAMESPACE}" rollout status deployment/coordinator --timeout=120s
sleep 3

TX_A_STATE="$(db_query coordinator-db coordinator "SELECT state FROM tx_journal WHERE request_id='${KEY_A}';")"
assert_eq "Scenario A tx_journal resolved to ABORTED" "${TX_A_STATE}" "ABORTED"
assert_eq "Scenario A from-balance unchanged" "$(account_balance_db "${FROM}")" "${BAL_FROM_0}"
assert_eq "Scenario A to-balance unchanged" "$(account_balance_db "${TO}")" "${BAL_TO_0}"

# --- Scenario B: crash_after_decision (durable COMMIT_DECIDED must commit) ---
echo "Scenario B: Injecting FAULTS=crash_after_decision on coordinator Deployment..."
kubectl -n "${K8S_NAMESPACE}" set env deployment/coordinator FAULTS=crash_after_decision
kubectl -n "${K8S_NAMESPACE}" rollout status deployment/coordinator --timeout=120s

KEY_B="exp4-crash-decision-${EXP_TS}"
curl -sS -X POST "${GATEWAY_URL}/v1/transfers" \
  -H 'content-type: application/json' \
  -H "idempotency-key: ${KEY_B}" \
  -d "{\"from\":\"${FROM}\",\"to\":\"${TO}\",\"amount\":50}" > "${ARTIFACT_DIR}/scenario-b-response.json" || true
cat "${ARTIFACT_DIR}/scenario-b-response.json" || true
echo ""

echo "Clearing FAULTS on coordinator so Kubernetes restarts and completes COMMIT..."
kubectl -n "${K8S_NAMESPACE}" set env deployment/coordinator FAULTS=""
kubectl -n "${K8S_NAMESPACE}" rollout status deployment/coordinator --timeout=120s
sleep 3

TX_B_STATE="$(db_query coordinator-db coordinator "SELECT state FROM tx_journal WHERE request_id='${KEY_B}';")"
assert_eq "Scenario B tx_journal resolved to COMMITTED" "${TX_B_STATE}" "COMMITTED"
assert_eq "Scenario B from-balance debited by 50" "$(account_balance_db "${FROM}")" "$((BAL_FROM_0 - 50))"
assert_eq "Scenario B to-balance credited by 50" "$(account_balance_db "${TO}")" "$((BAL_TO_0 + 50))"

EXPECTED_TOTAL="${INITIAL_TOTAL}" bash scripts/k8s/verify-state.sh
echo "PASS: Experiment 4 (Coordinator Interruption) succeeded."
