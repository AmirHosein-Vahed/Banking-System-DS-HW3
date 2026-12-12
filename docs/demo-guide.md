# Assignment 3 — Demo Video Runbook (≤ 20 Minutes)

Follow this exact sequence to cover every item required on page 4 of `Assignment 3.pdf`.

## 0. Pre-Demo Setup (Before Recording)

```bash
minikube start --cpus=4 --memory=6144 --cni=calico
minikube addons enable metrics-server
minikube addons enable ingress
make k8s-deploy
export GATEWAY_URL="http://$(minikube ip):30080"
```

## 1. Deployed System on Minikube (2 min)

```bash
kubectl -n banking get pods,svc,statefulsets,pvc,hpa,ingress,networkpolicies -o wide
curl -s "${GATEWAY_URL}/v1/status" | jq
```

Highlight:
- Stateless Deployments (`gateway`, `shard-a`, `shard-b`, `coordinator`) and StatefulSets (`shard-a-db`, `shard-b-db`, `coordinator-db`).
- PersistentVolumeClaims (`data-shard-a-db-0/1`, `data-shard-b-db-0/1`, `data-coordinator-db-0/1`).
- External entry points: NodePort `:30080` and `gateway-ingress`.

## 2. Normal Banking Operations & Shard-Aware Routing (2 min)

```bash
# Shard A (A0001-A1000) vs Shard B (A1001-A2000) headers
curl -si "${GATEWAY_URL}/v1/accounts/A0500/balance" | grep -iE 'x-shard-id|x-replica-id|x-app-version|^\{'
curl -si "${GATEWAY_URL}/v1/accounts/A1500/balance" | grep -iE 'x-shard-id|x-replica-id|x-app-version|^\{'

# Deposit & Withdraw
curl -s -X POST "${GATEWAY_URL}/v1/accounts/A0500/deposits" -H 'content-type: application/json' -H 'idempotency-key: demo-1' -d '{"amount": 100}' | jq
curl -s -X POST "${GATEWAY_URL}/v1/accounts/A0500/withdrawals" -H 'content-type: application/json' -H 'idempotency-key: demo-2' -d '{"amount": 40}' | jq

# Same-shard transfer & Cross-shard 2PC transfer
curl -s -X POST "${GATEWAY_URL}/v1/transfers" -H 'content-type: application/json' -H 'idempotency-key: demo-3' -d '{"from":"A0500","to":"A0501","amount":10}' | jq
curl -s -X POST "${GATEWAY_URL}/v1/transfers" -H 'content-type: application/json' -H 'idempotency-key: demo-4' -d '{"from":"A0500","to":"A1500","amount":20}' | jq
```

## 3. Database Replication to Standby (2 min)

```bash
# Show streaming replication active on primary
kubectl -n banking exec shard-a-db-0 -- psql -U banking -d shard_a -c "SELECT client_addr, state, sync_state, sent_lsn, replay_lsn FROM pg_stat_replication;"

# Confirm standby is in recovery and has the exact replicated balance for A0500
kubectl -n banking exec shard-a-db-1 -- psql -U banking -d shard_a -c "SELECT pg_is_in_recovery();"
kubectl -n banking exec shard-a-db-1 -- psql -U banking -d shard_a -c "SELECT account_id, balance FROM accounts WHERE account_id IN ('A0500', 'A0501');"
```

## 4. Failures & Recovery (5 min)

```bash
make k8s-exp1   # Application Pod failure + self-healing + DB verification
make k8s-exp2   # Primary DB failure + fencing failover + standby rejoin + DB verification
make k8s-exp4   # Coordinator interruption (crash_after_prepare & crash_after_decision) + tx_journal verification
```

## 5. Autoscaling Under Real Load (3 min)

```bash
make k8s-exp5
# Show HPA scaling events and metrics
kubectl -n banking describe hpa shard-a-hpa | tail -n 20
curl -s "${GATEWAY_URL}/metrics" | head -n 30
```

## 6. Rolling Update Under Load & Rollback (3 min)

```bash
make k8s-exp6
kubectl -n banking rollout history deployment/shard-a
```

## 7. Repeated Client Requests & Enforced Security Restriction (2 min)

```bash
make k8s-exp7
```

Highlight:
- 5 identical deposit retries and 5 identical cross-shard transfer retries produce exactly 1 DB mutation.
- `shard-a` Pod connects to `shard-a-db-primary:5432` (`ALLOWED`), but is blocked from `shard-b-db-primary:5432` (`BLOCKED`) by `NetworkPolicy`.

## 8. Bonus I & II (If Demonstrating Multi-VM Cluster)

- **Bonus I:** Show `kubectl get nodes -o wide` (3 VMs) and `kubectl -n banking get pods -o wide` spread across `vm2` and `vm3`, then run `bash scripts/multi-vm/bonus1-worker-interruption.sh vm2`.
- **Bonus II Scenario A:** Power off / destroy worker `vm2` mid-transaction, then run `bash scripts/multi-vm/bonus2-worker-loss-recovery.sh vm2`.
- **Bonus II Scenario B:** Destroy control plane `vm1`, restore etcd snapshot on replacement VM with `sudo bash scripts/multi-vm/bonus2-control-plane-recovery.sh ...`, show `kubectl get nodes` + `make k8s-verify`.
