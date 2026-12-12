#!/usr/bin/env bash
# Controlled, split-brain-safe PostgreSQL primary failover on Kubernetes.
# Usage: bash scripts/k8s/failover-db.sh <shard-a-db|shard-b-db|coordinator-db> [target-standby-pod]
set -euo pipefail

NAMESPACE="${K8S_NAMESPACE:-banking}"
STS="${1:?usage: failover-db.sh <shard-a-db|shard-b-db|coordinator-db> [target-standby-pod]}"
TARGET_STANDBY="${2:-}"

case "${STS}" in
  shard-a-db) DB_NAME="shard_a" ;;
  shard-b-db) DB_NAME="shard_b" ;;
  coordinator-db) DB_NAME="coordinator" ;;
  *) echo "Unknown database StatefulSet: ${STS}" >&2; exit 1 ;;
esac

log() { printf '[db-failover:%s] %s\n' "${STS}" "$*"; }

CURRENT_PRIMARY="$(kubectl -n "${NAMESPACE}" get pods -l "app=${STS},db-role=primary" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -z "${TARGET_STANDBY}" ]]; then
  TARGET_STANDBY="$(kubectl -n "${NAMESPACE}" get pods -l "app=${STS},db-role=standby" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
fi

if [[ -z "${TARGET_STANDBY}" ]]; then
  echo "No standby pod found for ${STS} (label app=${STS},db-role=standby)" >&2
  exit 1
fi

log "Current primary: ${CURRENT_PRIMARY:-<none>} | Target standby: ${TARGET_STANDBY}"

# Step 1: Fence old primary BEFORE promotion so at most one writable DB ever exists.
if [[ -n "${CURRENT_PRIMARY}" ]]; then
  log "Step 1: Fencing old primary ${CURRENT_PRIMARY} (removing db-role=primary label)..."
  kubectl -n "${NAMESPACE}" label pod "${CURRENT_PRIMARY}" db-role=fenced --overwrite
  # Best-effort immediate read-only/stop if the pod is still reachable.
  kubectl -n "${NAMESPACE}" exec "${CURRENT_PRIMARY}" -- sh -c \
    'pg_ctl -D /var/lib/postgresql/data/pgdata stop -m fast >/dev/null 2>&1 || true' || true
fi

# Step 2: Verify target standby is currently in recovery before promotion.
IN_RECOVERY="$(kubectl -n "${NAMESPACE}" exec "${TARGET_STANDBY}" -- \
  psql -U banking -d "${DB_NAME}" -tAc "SELECT pg_is_in_recovery();" | tr -d '[:space:]')"
log "Step 2: ${TARGET_STANDBY} pg_is_in_recovery() = ${IN_RECOVERY}"

if [[ "${IN_RECOVERY}" == "t" ]]; then
  log "Step 3: Promoting ${TARGET_STANDBY} to writable primary..."
  kubectl -n "${NAMESPACE}" exec "${TARGET_STANDBY}" -- \
    psql -U banking -d "${DB_NAME}" -tAc "SELECT pg_promote(true, 30);" >/dev/null
fi

# Step 4: Confirm writable state (pg_is_in_recovery() == f) before routing traffic.
for _ in $(seq 1 20); do
  STATE="$(kubectl -n "${NAMESPACE}" exec "${TARGET_STANDBY}" -- \
    psql -U banking -d "${DB_NAME}" -tAc "SELECT pg_is_in_recovery();" | tr -d '[:space:]')"
  if [[ "${STATE}" == "f" ]]; then
    break
  fi
  sleep 1
done

STATE="$(kubectl -n "${NAMESPACE}" exec "${TARGET_STANDBY}" -- \
  psql -U banking -d "${DB_NAME}" -tAc "SELECT pg_is_in_recovery();" | tr -d '[:space:]')"
if [[ "${STATE}" != "f" ]]; then
  echo "Promotion failed: ${TARGET_STANDBY} is still in recovery (${STATE})" >&2
  exit 1
fi

# Step 5: Route <sts>-primary Service to the newly promoted primary.
log "Step 4: Labeling ${TARGET_STANDBY} with db-role=primary..."
kubectl -n "${NAMESPACE}" label pod "${TARGET_STANDBY}" db-role=primary --overwrite

# Verify invariant: at most one primary pod exists in the StatefulSet.
PRIMARY_COUNT="$(kubectl -n "${NAMESPACE}" get pods -l "app=${STS},db-role=primary" --no-headers | wc -l | tr -d '[:space:]')"
if [[ "${PRIMARY_COUNT}" != "1" ]]; then
  echo "SAFETY VIOLATION: expected exactly 1 primary pod for ${STS}, found ${PRIMARY_COUNT}" >&2
  exit 1
fi

log "Failover complete: ${TARGET_STANDBY} is now the sole writable primary for ${STS}."
