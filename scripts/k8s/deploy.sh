#!/usr/bin/env bash
# Deploy the Distributed Banking Platform onto Kubernetes (Minikube or Multi-VM).
set -euo pipefail

NAMESPACE="${K8S_NAMESPACE:-banking}"
OVERLAY="${K8S_OVERLAY:-k8s/overlays/minikube}"
IMAGE="${BANKING_IMAGE:-ds-banking:0.2.0}"
SKIP_BUILD="${SKIP_BUILD:-0}"

log() { printf '[k8s-deploy] %s\n' "$*"; }

if [[ "$SKIP_BUILD" != "1" ]]; then
  if command -v minikube >/dev/null 2>&1 && minikube status >/dev/null 2>&1; then
    log "Building image ${IMAGE} inside Minikube Docker daemon..."
    eval "$(minikube -p minikube docker-env)"
    docker build -t "${IMAGE}" .
  else
    log "Building image ${IMAGE} with local Docker..."
    docker build -t "${IMAGE}" .
  fi
fi

log "Applying Kustomize overlay: ${OVERLAY}"
kubectl apply -k "${OVERLAY}"

log "Waiting for PostgreSQL StatefulSets to become Ready..."
for sts in shard-a-db shard-b-db coordinator-db; do
  kubectl -n "${NAMESPACE}" rollout status "statefulset/${sts}" --timeout=300s
  # Assign deterministic initial db-role labels: ordinal 0 = primary, ordinal >=1 = standby
  replicas="$(kubectl -n "${NAMESPACE}" get statefulset "${sts}" -o jsonpath='{.spec.replicas}')"
  kubectl -n "${NAMESPACE}" label pod "${sts}-0" db-role=primary --overwrite
  for ((i = 1; i < replicas; i++)); do
    kubectl -n "${NAMESPACE}" label pod "${sts}-${i}" db-role=standby --overwrite
  done
done

log "Running idempotent bootstrap Job (migrations + 2,000-account seed)..."
kubectl -n "${NAMESPACE}" delete job banking-bootstrap --ignore-not-found
kubectl apply -f k8s/base/bootstrap-job.yaml
kubectl -n "${NAMESPACE}" wait --for=condition=complete job/banking-bootstrap --timeout=180s

log "Waiting for stateless application Deployments..."
for dep in shard-a shard-b coordinator gateway; do
  kubectl -n "${NAMESPACE}" rollout status "deployment/${dep}" --timeout=240s
done

log "Deployment summary:"
kubectl -n "${NAMESPACE}" get pods,svc,statefulsets,pvc,hpa -o wide

if command -v minikube >/dev/null 2>&1 && minikube status >/dev/null 2>&1; then
  MINIKUBE_IP="$(minikube ip)"
  log "Gateway NodePort URL: http://${MINIKUBE_IP}:30080"
  log "Prometheus UI URL:    http://${MINIKUBE_IP}:30090"
fi
