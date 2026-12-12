#!/usr/bin/env bash
# Expert Bonus II (Scenario B): Permanent Control-Plane VM Loss & Disaster Recovery
# Restores Kubernetes cluster control plane from an etcd snapshot on a replacement VM
# (or promoted surviving worker) without disturbing running PostgreSQL data.
#
# Prerequisites on the control plane prior to failure:
#   ETCDCTL_API=3 etcdctl snapshot save /var/backups/etcd/snapshot.db \
#     --endpoints=https://127.0.0.1:2379 \
#     --cacert=/etc/kubernetes/pki/etcd/ca.crt \
#     --cert=/etc/kubernetes/pki/etcd/server.crt \
#     --key=/etc/kubernetes/pki/etcd/server.key
#   Backup /etc/kubernetes/pki/ and /var/backups/etcd/snapshot.db off-host (e.g., to VM2/VM3).
#
# Usage (run as root on the replacement control-plane VM):
#   sudo bash scripts/multi-vm/bonus2-control-plane-recovery.sh /path/to/snapshot.db /path/to/pki-backup.tar.gz <advertise-ip>
set -euo pipefail

SNAPSHOT_PATH="${1:?usage: bonus2-control-plane-recovery.sh <etcd-snapshot.db> <pki-backup.tar.gz> <new-cp-ip>}"
PKI_ARCHIVE="${2:?usage: bonus2-control-plane-recovery.sh <etcd-snapshot.db> <pki-backup.tar.gz> <new-cp-ip>}"
NEW_CP_IP="${3:?usage: bonus2-control-plane-recovery.sh <etcd-snapshot.db> <pki-backup.tar.gz> <new-cp-ip>}"

log() { printf '[bonus2-dr-cp] %s\n' "$*"; }

log "Step 1: Restoring Kubernetes PKI certificates from ${PKI_ARCHIVE}..."
mkdir -p /etc/kubernetes/pki
tar -xzf "${PKI_ARCHIVE}" -C /etc/kubernetes/

log "Step 2: Restoring etcd data directory from snapshot ${SNAPSHOT_PATH}..."
rm -rf /var/lib/etcd
ETCDCTL_API=3 etcdctl snapshot restore "${SNAPSHOT_PATH}" --data-dir=/var/lib/etcd

log "Step 3: Re-initializing Kubernetes control plane with restored etcd..."
kubeadm init \
  --apiserver-advertise-address="${NEW_CP_IP}" \
  --pod-network-cidr=192.168.0.0/16 \
  --ignore-preflight-errors=DirAvailable--var-lib-etcd

mkdir -p "${HOME}/.kube"
cp -f /etc/kubernetes/admin.conf "${HOME}/.kube/config"
chown "$(id -u):$(id -g)" "${HOME}/.kube/config"

log "Step 4: Verifying restored cluster nodes and banking namespace workloads..."
kubectl get nodes -o wide
kubectl -n banking get pods,svc,statefulsets,pvc -o wide

log "Next: Update kubelet/kube-proxy API server endpoint on surviving workers if the control-plane IP changed, then run: bash scripts/k8s/verify-state.sh"
