#!/usr/bin/env bash
# Verify actual PostgreSQL database state, replication health, and 2PC invariants across all shards.
set -euo pipefail

NAMESPACE="${K8S_NAMESPACE:-banking}"
EXPECTED_TOTAL="${EXPECTED_TOTAL:-2000000}"

primary_pod() {
  local sts="$1"
  kubectl -n "${NAMESPACE}" get pods -l "app=${sts},db-role=primary" -o jsonpath='{.items[0].metadata.name}'
}

psql_primary() {
  local sts="$1"
  local db="$2"
  local sql="$3"
  local pod
  pod="$(primary_pod "${sts}")"
  kubectl -n "${NAMESPACE}" exec "${pod}" -- psql -U banking -d "${db}" -tAc "${sql}" | tr -d '[:space:]'
}

echo "=== Database & Transaction Invariant Verification (namespace=${NAMESPACE}) ==="

# 1. Verify exactly one writable primary per StatefulSet
for pair in "shard-a-db:shard_a" "shard-b-db:shard_b" "coordinator-db:coordinator"; do
  sts="${pair%%:*}"
  db="${pair##*:}"
  writable_count=0
  for pod in $(kubectl -n "${NAMESPACE}" get pods -l "app=${sts}" -o jsonpath='{.items[*].metadata.name}'); do
    rec="$(kubectl -n "${NAMESPACE}" exec "${pod}" -- psql -U banking -d "${db}" -tAc "SELECT pg_is_in_recovery();" 2>/dev/null | tr -d '[:space:]' || echo "down")"
    role="$(kubectl -n "${NAMESPACE}" get pod "${pod}" -o jsonpath='{.metadata.labels.db-role}')"
    printf '  %-20s label=%-10s pg_is_in_recovery=%s\n' "${pod}" "${role:-none}" "${rec}"
    if [[ "${rec}" == "f" ]]; then
      writable_count=$((writable_count + 1))
    fi
  done
  if [[ "${writable_count}" -ne 1 ]]; then
    echo "FAIL: ${sts} has ${writable_count} writable databases (expected exactly 1)" >&2
    exit 1
  fi
done

# 2. Verify account counts, non-negative balances, and money conservation
COUNT_A="$(psql_primary shard-a-db shard_a "SELECT count(*) FROM accounts;")"
COUNT_B="$(psql_primary shard-b-db shard_b "SELECT count(*) FROM accounts;")"
SUM_A="$(psql_primary shard-a-db shard_a "SELECT coalesce(sum(balance), 0) FROM accounts;")"
SUM_B="$(psql_primary shard-b-db shard_b "SELECT coalesce(sum(balance), 0) FROM accounts;")"
MIN_A="$(psql_primary shard-a-db shard_a "SELECT coalesce(min(balance), 0) FROM accounts;")"
MIN_B="$(psql_primary shard-b-db shard_b "SELECT coalesce(min(balance), 0) FROM accounts;")"
TOTAL=$((SUM_A + SUM_B))

printf '  Shard A: accounts=%s sum=%s min=%s\n' "${COUNT_A}" "${SUM_A}" "${MIN_A}"
printf '  Shard B: accounts=%s sum=%s min=%s\n' "${COUNT_B}" "${SUM_B}" "${MIN_B}"
printf '  Total balance across all shards: %s (expected %s)\n' "${TOTAL}" "${EXPECTED_TOTAL}"

if [[ "${COUNT_A}" -ne 1000 || "${COUNT_B}" -ne 1000 ]]; then
  echo "FAIL: expected 1000 accounts per shard" >&2
  exit 1
fi
if [[ "${MIN_A}" -lt 0 || "${MIN_B}" -lt 0 ]]; then
  echo "FAIL: negative account balance detected" >&2
  exit 1
fi
if [[ "${TOTAL}" -ne "${EXPECTED_TOTAL}" ]]; then
  echo "FAIL: money conservation violated (${TOTAL} != ${EXPECTED_TOTAL})" >&2
  exit 1
fi

# 3. Verify zero leaked prepared transactions on both shards
PREP_A="$(psql_primary shard-a-db shard_a "SELECT count(*) FROM pg_prepared_xacts;")"
PREP_B="$(psql_primary shard-b-db shard_b "SELECT count(*) FROM pg_prepared_xacts;")"
printf '  Prepared xacts: shard-a=%s shard-b=%s\n' "${PREP_A}" "${PREP_B}"
if [[ "${PREP_A}" -ne 0 || "${PREP_B}" -ne 0 ]]; then
  echo "FAIL: leaked prepared transactions detected" >&2
  exit 1
fi

# 4. Verify coordinator tx_journal has zero stuck non-terminal transactions
UNRESOLVED="$(psql_primary coordinator-db coordinator "SELECT count(*) FROM tx_journal WHERE state NOT IN ('COMMITTED', 'ABORTED');")"
TX_SUMMARY="$(kubectl -n "${NAMESPACE}" exec "$(primary_pod coordinator-db)" -- psql -U banking -d coordinator -tAc "SELECT state || '=' || count(*) FROM tx_journal GROUP BY state ORDER BY state;" | tr '\n' ' ')"
printf '  Coordinator tx_journal: %s (unresolved=%s)\n' "${TX_SUMMARY:-empty}" "${UNRESOLVED}"
if [[ "${UNRESOLVED}" -ne 0 ]]; then
  echo "FAIL: ${UNRESOLVED} unresolved coordinator transactions remain" >&2
  exit 1
fi

# 5. Report streaming replication status on each primary
for pair in "shard-a-db:shard_a" "shard-b-db:shard_b" "coordinator-db:coordinator"; do
  sts="${pair%%:*}"
  db="${pair##*:}"
  repl="$(psql_primary "${sts}" "${db}" "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming';")"
  printf '  Streaming standbys connected to %s primary: %s\n' "${sts}" "${repl}"
done

echo "PASS: All database, replication, balance, and 2PC invariants verified."
