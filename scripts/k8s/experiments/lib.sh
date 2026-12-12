#!/usr/bin/env bash
# Shared helper library for Assignment 3 Kubernetes failure experiments.
set -euo pipefail

export K8S_NAMESPACE="${K8S_NAMESPACE:-banking}"

if [[ -z "${GATEWAY_URL:-}" ]]; then
  if command -v minikube >/dev/null 2>&1 && minikube status >/dev/null 2>&1; then
    GATEWAY_URL="http://$(minikube ip):30080"
  else
    NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || echo '127.0.0.1')"
    GATEWAY_URL="http://${NODE_IP}:30080"
  fi
fi
export GATEWAY_URL

EXP_TS="$(date -u +%Y%m%dT%H%M%SZ)"

init_experiment() {
  local name="$1"
  ARTIFACT_DIR="artifacts/k8s-${EXP_TS}-${name}"
  mkdir -p "${ARTIFACT_DIR}"
  exec > >(tee -a "${ARTIFACT_DIR}/experiment.log") 2>&1
  echo "============================================================"
  echo "Experiment: ${name}"
  echo "Timestamp:  ${EXP_TS}"
  echo "Namespace:  ${K8S_NAMESPACE}"
  echo "Gateway:    ${GATEWAY_URL}"
  echo "============================================================"
}

primary_pod() {
  local sts="$1"
  kubectl -n "${K8S_NAMESPACE}" get pods -l "app=${sts},db-role=primary" -o jsonpath='{.items[0].metadata.name}'
}

db_query() {
  local sts="$1"
  local db="$2"
  local sql="$3"
  local pod
  pod="$(primary_pod "${sts}")"
  kubectl -n "${K8S_NAMESPACE}" exec "${pod}" -- psql -U banking -d "${db}" -tAc "${sql}" | tr -d '[:space:]'
}

total_money() {
  local sum_a sum_b
  sum_a="$(db_query shard-a-db shard_a "SELECT coalesce(sum(balance), 0) FROM accounts;")"
  sum_b="$(db_query shard-b-db shard_b "SELECT coalesce(sum(balance), 0) FROM accounts;")"
  echo $((sum_a + sum_b))
}

account_balance_db() {
  local account="$1"
  local num="${account#A}"
  num=$((10#$num))
  if (( num <= 1000 )); then
    db_query shard-a-db shard_a "SELECT balance FROM accounts WHERE account_id='${account}';"
  else
    db_query shard-b-db shard_b "SELECT balance FROM accounts WHERE account_id='${account}';"
  fi
}

wait_gateway_ready() {
  for _ in $(seq 1 60); do
    if curl -fsS "${GATEWAY_URL}/readyz" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo "FAIL: gateway did not become ready at ${GATEWAY_URL}/readyz" >&2
  exit 1
}

assert_eq() {
  local label="$1"
  local actual="$2"
  local expected="$3"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "FAIL [${label}]: expected '${expected}', got '${actual}'" >&2
    exit 1
  fi
  echo "OK   [${label}]: ${actual}"
}
