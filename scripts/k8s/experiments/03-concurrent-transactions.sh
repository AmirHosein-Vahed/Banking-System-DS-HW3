#!/usr/bin/env bash
# Experiment 3: Concurrent Transactions
# Runs concurrent deposits, withdrawals, same-shard transfers, and opposing cross-shard
# 2PC transfers simultaneously, then verifies exact balances and money conservation in DB.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

init_experiment "03-concurrent-transactions"
wait_gateway_ready

INITIAL_TOTAL="$(total_money)"
A1="A0301"
A2="A0302"
B1="A1301"
B2="A1302"

BAL_A1_0="$(account_balance_db "${A1}")"
BAL_A2_0="$(account_balance_db "${A2}")"
BAL_B1_0="$(account_balance_db "${B1}")"
BAL_B2_0="$(account_balance_db "${B2}")"
echo "Initial balances: ${A1}=${BAL_A1_0} ${A2}=${BAL_A2_0} ${B1}=${BAL_B1_0} ${B2}=${BAL_B2_0} total=${INITIAL_TOTAL}"

# Launch 4 concurrent workloads:
#  1) 40 same-shard transfers A0301 -> A0302 (amount 2)
#  2) 40 reverse same-shard transfers A0302 -> A0301 (amount 2) [deadlock test]
#  3) 30 cross-shard transfers A0301 -> A1301 (amount 3)
#  4) 30 reverse cross-shard transfers A1301 -> A0301 (amount 3)
npx tsx scripts/load.ts --url "${GATEWAY_URL}" --action transfer --account "${A1}" --to "${A2}" --amount 2 --count 40 --concurrency 10 > "${ARTIFACT_DIR}/same-fwd.json" &
P1=$!
npx tsx scripts/load.ts --url "${GATEWAY_URL}" --action transfer --account "${A2}" --to "${A1}" --amount 2 --count 40 --concurrency 10 > "${ARTIFACT_DIR}/same-rev.json" &
P2=$!
npx tsx scripts/load.ts --url "${GATEWAY_URL}" --action transfer --account "${A1}" --to "${B1}" --amount 3 --count 30 --concurrency 8 > "${ARTIFACT_DIR}/cross-fwd.json" &
P3=$!
npx tsx scripts/load.ts --url "${GATEWAY_URL}" --action transfer --account "${B1}" --to "${A1}" --amount 3 --count 30 --concurrency 8 > "${ARTIFACT_DIR}/cross-rev.json" &
P4=$!

wait "${P1}" "${P2}" "${P3}" "${P4}"

for f in same-fwd same-rev cross-fwd cross-rev; do
  echo "--- ${f} ---"
  cat "${ARTIFACT_DIR}/${f}.json"
done

FINAL_TOTAL="$(total_money)"
BAL_A1_1="$(account_balance_db "${A1}")"
BAL_A2_1="$(account_balance_db "${A2}")"
BAL_B1_1="$(account_balance_db "${B1}")"
BAL_B2_1="$(account_balance_db "${B2}")"

echo "Final balances: ${A1}=${BAL_A1_1} ${A2}=${BAL_A2_1} ${B1}=${BAL_B1_1} ${B2}=${BAL_B2_1} total=${FINAL_TOTAL}"
assert_eq "Total money strictly conserved across concurrent local + 2PC transfers" "${FINAL_TOTAL}" "${INITIAL_TOTAL}"
assert_eq "Pairwise sum conserved (A1+A2+B1)" "$((BAL_A1_1 + BAL_A2_1 + BAL_B1_1))" "$((BAL_A1_0 + BAL_A2_0 + BAL_B1_0))"

EXPECTED_TOTAL="${INITIAL_TOTAL}" bash scripts/k8s/verify-state.sh
echo "PASS: Experiment 3 (Concurrent Transactions) succeeded."
