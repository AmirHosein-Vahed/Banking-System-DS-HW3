#!/usr/bin/env bash
# Experiment 2: Primary Database Failure & Failover
# 1) Commits a marker deposit on Shard A and verifies replication to standby.
# 2) Proves data survives primary Pod deletion (PVC persistence).
# 3) Executes primary DB failure + controlled failover to standby, proving zero lost
#    committed state, exactly one writable DB, and continued writes after failover.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

init_experiment "02-primary-db-failure"
wait_gateway_ready

ACCOUNT="A0202"
INITIAL_TOTAL="$(total_money)"
INITIAL_BAL="$(account_balance_db "${ACCOUNT}")"
echo "Initial DB state: total=${INITIAL_TOTAL}, ${ACCOUNT}=${INITIAL_BAL}"

# Step 1: Commit a deposit before failure
MARKER_KEY="exp2-pre-failover-${EXP_TS}"
curl -fsS -X POST "${GATEWAY_URL}/v1/accounts/${ACCOUNT}/deposits" \
  -H 'content-type: application/json' \
  -H "idempotency-key: ${MARKER_KEY}" \
  -d '{"amount": 25}' | tee "${ARTIFACT_DIR}/pre-failover-deposit.json"
echo ""

sleep 2
PRIMARY_BEFORE="$(primary_pod shard-a-db)"
STANDBY_BEFORE="$(kubectl -n "${K8S_NAMESPACE}" get pods -l app=shard-a-db,db-role=standby -o jsonpath='{.items[0].metadata.name}')"
echo "Primary before failure: ${PRIMARY_BEFORE} | Standby: ${STANDBY_BEFORE}"

STANDBY_BAL="$(kubectl -n "${K8S_NAMESPACE}" exec "${STANDBY_BEFORE}" -- \
  psql -U banking -d shard_a -tAc "SELECT balance FROM accounts WHERE account_id='${ACCOUNT}';" | tr -d '[:space:]')"
assert_eq "Standby replicated pre-failover deposit" "${STANDBY_BAL}" "$((INITIAL_BAL + 25))"

# Step 2: Fail over primary to standby with fencing
echo "Injecting primary DB failure on ${PRIMARY_BEFORE} and promoting ${STANDBY_BEFORE}..."
bash scripts/k8s/failover-db.sh shard-a-db "${STANDBY_BEFORE}"

# Wait for shard-a pods to reconnect and report ready on new primary
sleep 3
wait_gateway_ready

# Step 3: Verify committed deposit survived on new primary AND new writes succeed
BAL_AFTER_FAILOVER="$(account_balance_db "${ACCOUNT}")"
assert_eq "Committed balance preserved after failover" "${BAL_AFTER_FAILOVER}" "$((INITIAL_BAL + 25))"

POST_KEY="exp2-post-failover-${EXP_TS}"
curl -fsS -X POST "${GATEWAY_URL}/v1/accounts/${ACCOUNT}/deposits" \
  -H 'content-type: application/json' \
  -H "idempotency-key: ${POST_KEY}" \
  -d '{"amount": 15}' | tee "${ARTIFACT_DIR}/post-failover-deposit.json"
echo ""

FINAL_BAL="$(account_balance_db "${ACCOUNT}")"
FINAL_TOTAL="$(total_money)"
assert_eq "Post-failover write persisted on promoted primary" "${FINAL_BAL}" "$((INITIAL_BAL + 40))"
assert_eq "Money conservation holds across failover" "${FINAL_TOTAL}" "$((INITIAL_TOTAL + 40))"

# Step 4: Rejoin former primary as a streaming standby to restore redundancy
echo "Rejoining former primary ${PRIMARY_BEFORE} as standby..."
bash scripts/k8s/rejoin-standby.sh shard-a-db "${PRIMARY_BEFORE}"

EXPECTED_TOTAL="${FINAL_TOTAL}" bash scripts/k8s/verify-state.sh
echo "PASS: Experiment 2 (Primary Database Failure & Failover) succeeded."
