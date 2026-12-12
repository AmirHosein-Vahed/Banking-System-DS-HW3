#!/usr/bin/env bash
# Advanced Bonus I: Worker Node Interruption under Concurrent Load
# Simulates interruption of a worker VM (e.g., vm2), fences any DB primary hosted on that
# worker, promotes the surviving cross-worker standby on vm3, and verifies zero split-brain
# and intact balances.
# Usage: bash scripts/multi-vm/bonus1-worker-interruption.sh <lost-worker-node>
set -euo pipefail

NAMESPACE="${K8S_NAMESPACE:-banking}"
LOST_NODE="${1:?usage: bonus1-worker-interruption.sh <lost-worker-node>}"

log() { printf '[bonus1-worker-failover] %s\n' "$*"; }

log "Inspecting pod placement across nodes before interruption:"
kubectl -n "${NAMESPACE}" get pods -o wide

log "Cordoning interrupted worker node ${LOST_NODE}..."
kubectl cordon "${LOST_NODE}"

# For every DB StatefulSet whose current primary is on LOST_NODE, promote a standby on a surviving node
for sts in shard-a-db shard-b-db coordinator-db; do
  PRIMARY_POD="$(kubectl -n "${NAMESPACE}" get pods -l "app=${sts},db-role=primary" -o jsonpath='{.items[0].metadata.name}')"
  PRIMARY_NODE="$(kubectl -n "${NAMESPACE}" get pod "${PRIMARY_POD}" -o jsonpath='{.spec.nodeName}')"
  if [[ "${PRIMARY_NODE}" == "${LOST_NODE}" ]]; then
    SURVIVING_STANDBY="$(kubectl -n "${NAMESPACE}" get pods -l "app=${sts},db-role=standby" \
      -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' \
      | awk -v lost="${LOST_NODE}" '$2 != lost {print $1; exit}')"
    if [[ -z "${SURVIVING_STANDBY}" ]]; then
      echo "ERROR: No surviving standby for ${sts} outside ${LOST_NODE}" >&2
      exit 1
    fi
    log "${sts} primary ${PRIMARY_POD} is on ${LOST_NODE}; failing over to ${SURVIVING_STANDBY}..."
    bash scripts/k8s/failover-db.sh "${sts}" "${SURVIVING_STANDBY}"
  else
    log "${sts} primary ${PRIMARY_POD} is already on healthy node ${PRIMARY_NODE}."
  fi
done

log "Verifying database and 2PC integrity after worker interruption..."
bash scripts/k8s/verify-state.sh
log "Bonus I worker interruption recovery complete."
