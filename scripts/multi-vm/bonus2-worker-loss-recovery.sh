#!/usr/bin/env bash
# Expert Bonus II (Scenario A): Permanent Worker VM Loss & Disaster Recovery
# Recovers from permanent destruction of a worker VM and its local disks:
#   1) Removes the dead node and deletes terminating StatefulSet pods/PVCs bound to it.
#   2) Promotes surviving cross-worker standbys (ensuring at most one writable DB per shard).
#   3) Waits for coordinator 2PC startup/interval recovery to resolve any interrupted transfers.
#   4) Rebuilds DB standby redundancy on surviving/replacement worker nodes.
# Usage: bash scripts/multi-vm/bonus2-worker-loss-recovery.sh <destroyed-worker-node>
set -euo pipefail

NAMESPACE="${K8S_NAMESPACE:-banking}"
DEAD_NODE="${1:?usage: bonus2-worker-loss-recovery.sh <destroyed-worker-node>}"

log() { printf '[bonus2-dr-worker] %s\n' "$*"; }

# Step 1: Promote surviving cross-worker standbys BEFORE deleting dead pods
for sts in shard-a-db shard-b-db coordinator-db; do
  PRIMARY_POD="$(kubectl -n "${NAMESPACE}" get pods -l "app=${sts},db-role=primary" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  PRIMARY_NODE="$(kubectl -n "${NAMESPACE}" get pod "${PRIMARY_POD}" -o jsonpath='{.spec.nodeName}' 2>/dev/null || true)"
  if [[ -n "${PRIMARY_POD}" && "${PRIMARY_NODE}" == "${DEAD_NODE}" ]]; then
    SURVIVING_STANDBY="$(kubectl -n "${NAMESPACE}" get pods -l "app=${sts},db-role=standby" \
      -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' \
      | awk -v dead="${DEAD_NODE}" '$2 != dead {print $1; exit}')"
    log "Fencing dead primary ${PRIMARY_POD} on ${DEAD_NODE} and promoting ${SURVIVING_STANDBY}..."
    kubectl -n "${NAMESPACE}" label pod "${PRIMARY_POD}" db-role=fenced --overwrite
    bash scripts/k8s/failover-db.sh "${sts}" "${SURVIVING_STANDBY}"
  fi
done

# Step 2: Force-delete pods and orphaned local PVCs bound to the permanently destroyed worker
log "Cleaning up pods and lost local PVCs on permanently destroyed node ${DEAD_NODE}..."
for pod in $(kubectl -n "${NAMESPACE}" get pods --field-selector "spec.nodeName=${DEAD_NODE}" -o jsonpath='{.items[*].metadata.name}'); do
  kubectl -n "${NAMESPACE}" delete pod "${pod}" --grace-period=0 --force || true
  if [[ "${pod}" =~ ^(shard-a-db|shard-b-db|coordinator-db)-[0-9]+$ ]]; then
    kubectl -n "${NAMESPACE}" delete pvc "data-${pod}" --ignore-not-found || true
  fi
done

log "Removing permanently lost node ${DEAD_NODE} from cluster inventory..."
kubectl delete node "${DEAD_NODE}" --ignore-not-found

# Step 3: Wait for stateless workloads and rebuilt DB standby pods to come up on surviving/replacement worker
log "Waiting for application deployments and rebuilt standby DB pods..."
for dep in shard-a shard-b coordinator gateway; do
  kubectl -n "${NAMESPACE}" rollout status "deployment/${dep}" --timeout=240s
done
for sts in shard-a-db shard-b-db coordinator-db; do
  kubectl -n "${NAMESPACE}" rollout status "statefulset/${sts}" --timeout=300s
  for pod in $(kubectl -n "${NAMESPACE}" get pods -l "app=${sts}" -o jsonpath='{.items[*].metadata.name}'); do
    role="$(kubectl -n "${NAMESPACE}" get pod "${pod}" -o jsonpath='{.metadata.labels.db-role}')"
    if [[ "${role}" != "primary" ]]; then
      kubectl -n "${NAMESPACE}" label pod "${pod}" db-role=standby --overwrite
    fi
  done
done

# Step 4: Verify all DB invariants, replication, and resolved 2PC transactions
bash scripts/k8s/verify-state.sh
log "Bonus II Scenario A (Permanent Worker Loss) recovery complete."
