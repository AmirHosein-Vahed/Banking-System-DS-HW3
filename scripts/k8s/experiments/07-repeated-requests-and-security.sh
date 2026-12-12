#!/usr/bin/env bash
# Experiment 7: Repeated Client Requests (Idempotency) + Enforced Security Restriction (NetworkPolicy)
# 1) Sends 5 identical deposit requests and 5 identical cross-shard transfers with the same
#    Idempotency-Key; verifies exact single execution in PostgreSQL accounts & ledger_entries.
# 2) Verifies NetworkPolicy enforcement: shard-a Pod can reach shard-a-db-primary:5432,
#    but is BLOCKED from reaching shard-b-db-primary:5432.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

init_experiment "07-repeated-requests-and-security"
wait_gateway_ready

A="A0701"
B="A1701"
INITIAL_TOTAL="$(total_money)"
BAL_A_0="$(account_balance_db "${A}")"
BAL_B_0="$(account_balance_db "${B}")"
echo "Initial state: ${A}=${BAL_A_0}, ${B}=${BAL_B_0}, total=${INITIAL_TOTAL}"

# Part 1: Repeated deposit with identical Idempotency-Key
DEP_KEY="exp7-dup-deposit-${EXP_TS}"
for i in 1 2 3 4 5; do
  curl -fsS -X POST "${GATEWAY_URL}/v1/accounts/${A}/deposits" \
    -H 'content-type: application/json' \
    -H "idempotency-key: ${DEP_KEY}" \
    -d '{"amount": 30}' > "${ARTIFACT_DIR}/dup-deposit-${i}.json"
done
assert_eq "5 repeated deposits applied exactly once" "$(account_balance_db "${A}")" "$((BAL_A_0 + 30))"

# Part 2: Repeated cross-shard 2PC transfer with identical Idempotency-Key
XFER_KEY="exp7-dup-transfer-${EXP_TS}"
for i in 1 2 3 4 5; do
  curl -fsS -X POST "${GATEWAY_URL}/v1/transfers" \
    -H 'content-type: application/json' \
    -H "idempotency-key: ${XFER_KEY}" \
    -d "{\"from\":\"${A}\",\"to\":\"${B}\",\"amount\":20}" > "${ARTIFACT_DIR}/dup-transfer-${i}.json"
done
assert_eq "5 repeated cross-shard transfers debited A exactly once" "$(account_balance_db "${A}")" "$((BAL_A_0 + 10))"
assert_eq "5 repeated cross-shard transfers credited B exactly once" "$(account_balance_db "${B}")" "$((BAL_B_0 + 20))"

TX_ROWS="$(db_query coordinator-db coordinator "SELECT count(*) FROM tx_journal WHERE request_id='${XFER_KEY}';")"
assert_eq "Coordinator tx_journal has exactly 1 row for repeated transfer" "${TX_ROWS}" "1"

# Part 3: Verify NetworkPolicy isolation (shard-a -> shard-a-db ALLOWED, shard-a -> shard-b-db BLOCKED)
SHARD_A_POD="$(kubectl -n "${K8S_NAMESPACE}" get pods -l app=shard-a -o jsonpath='{.items[0].metadata.name}')"
echo "Testing NetworkPolicy from ${SHARD_A_POD}..."

ALLOWED="$(kubectl -n "${K8S_NAMESPACE}" exec "${SHARD_A_POD}" -- node -e "
const net = require('net');
const s = net.createConnection({ host: 'shard-a-db-primary.banking.svc.cluster.local', port: 5432, timeout: 3000 });
s.on('connect', () => { console.log('ALLOWED'); s.destroy(); process.exit(0); });
s.on('error', () => { console.log('BLOCKED'); process.exit(0); });
s.on('timeout', () => { console.log('BLOCKED'); s.destroy(); process.exit(0); });
")"
assert_eq "shard-a -> shard-a-db-primary:5432 is allowed" "${ALLOWED}" "ALLOWED"

BLOCKED="$(kubectl -n "${K8S_NAMESPACE}" exec "${SHARD_A_POD}" -- node -e "
const net = require('net');
const s = net.createConnection({ host: 'shard-b-db-primary.banking.svc.cluster.local', port: 5432, timeout: 3000 });
s.on('connect', () => { console.log('ALLOWED'); s.destroy(); process.exit(0); });
s.on('error', () => { console.log('BLOCKED'); process.exit(0); });
s.on('timeout', () => { console.log('BLOCKED'); s.destroy(); process.exit(0); });
")"
assert_eq "shard-a -> shard-b-db-primary:5432 is blocked by NetworkPolicy" "${BLOCKED}" "BLOCKED"

FINAL_TOTAL="$(total_money)"
assert_eq "Total money conserved" "${FINAL_TOTAL}" "$((INITIAL_TOTAL + 30))"
EXPECTED_TOTAL="${FINAL_TOTAL}" bash scripts/k8s/verify-state.sh
echo "PASS: Experiment 7 (Repeated Requests & NetworkPolicy Security) succeeded."
