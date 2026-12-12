#!/usr/bin/env bash
# Run all 7 required Assignment 3 Kubernetes failure experiments sequentially.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

EXPERIMENTS=(
  "01-app-pod-failure.sh"
  "02-primary-db-failure.sh"
  "03-concurrent-transactions.sh"
  "04-coordinator-interruption.sh"
  "05-autoscaling-under-load.sh"
  "06-rolling-update-under-load.sh"
  "07-repeated-requests-and-security.sh"
)

for script in "${EXPERIMENTS[@]}"; do
  echo ""
  echo ">>> Running ${script} <<<"
  bash "${DIR}/${script}"
done

echo ""
echo "============================================================"
echo "ALL 7 ASSIGNMENT 3 KUBERNETES EXPERIMENTS PASSED!"
echo "============================================================"
