#!/usr/bin/env bash
# Rebuild a fenced/former primary PostgreSQL Pod as a fresh streaming standby from the current primary.
# Usage: bash scripts/k8s/rejoin-standby.sh <shard-a-db|shard-b-db|coordinator-db> <standby-pod>
set -euo pipefail

NAMESPACE="${K8S_NAMESPACE:-banking}"
STS="${1:?usage: rejoin-standby.sh <shard-a-db|shard-b-db|coordinator-db> <standby-pod>}"
STANDBY_POD="${2:?usage: rejoin-standby.sh <shard-a-db|shard-b-db|coordinator-db> <standby-pod>}"

log() { printf '[db-rejoin:%s] %s\n' "${STS}" "$*"; }

PRIMARY_POD="$(kubectl -n "${NAMESPACE}" get pods -l "app=${STS},db-role=primary" -o jsonpath='{.items[0].metadata.name}')"
if [[ -z "${PRIMARY_POD}" || "${PRIMARY_POD}" == "${STANDBY_POD}" ]]; then
  echo "Refusing to rejoin ${STANDBY_POD}: active primary is '${PRIMARY_POD}'" >&2
  exit 1
fi

PRIMARY_HOST="${PRIMARY_POD}.${STS}-headless.${NAMESPACE}.svc.cluster.local"
log "Rebuilding ${STANDBY_POD} as streaming standby from primary ${PRIMARY_HOST}..."

kubectl -n "${NAMESPACE}" label pod "${STANDBY_POD}" db-role=rebuilding --overwrite
kubectl -n "${NAMESPACE}" exec "${STANDBY_POD}" -- sh -c "
  set -eu
  su-exec postgres pg_ctl -D /var/lib/postgresql/data/pgdata stop -m fast >/dev/null 2>&1 || true
  rm -rf /var/lib/postgresql/data/pgdata/*
  su-exec postgres sh -c \"PGPASSWORD=\\\"\$REPLICATION_PASSWORD\\\" pg_basebackup -h '${PRIMARY_HOST}' -p 5432 -U \\\"\$REPLICATION_USER\\\" -D /var/lib/postgresql/data/pgdata -Fp -Xs -P -R\"
  chmod 0700 /var/lib/postgresql/data/pgdata
"

log "Restarting ${STANDBY_POD} so StatefulSet starts it cleanly in hot standby mode..."
kubectl -n "${NAMESPACE}" delete pod "${STANDBY_POD}"
kubectl -n "${NAMESPACE}" wait --for=condition=ready "pod/${STANDBY_POD}" --timeout=180s
kubectl -n "${NAMESPACE}" label pod "${STANDBY_POD}" db-role=standby --overwrite

log "Rejoin complete: ${STANDBY_POD} is now replicating from ${PRIMARY_POD}."
