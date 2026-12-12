# Distributed Banking Platform — Assignment 3 (Kubernetes)

A fault-tolerant, cloud-native distributed banking platform built with TypeScript, Fastify, PostgreSQL 17 streaming replication, and Two-Phase Commit (2PC), deployed on **Kubernetes (Minikube & Multi-VM)** with autoscaling, rolling updates, NetworkPolicy isolation, Prometheus observability, and disaster recovery.

> **Backward Compatibility:** All Assignment 2 Docker Compose targets (`make up`, `make exp-all`, `npm test`) continue to work unchanged.

---

## Architecture Highlights

- **Shard-Aware Gateway (`Deployment`, 2–5 replicas, HPA, NodePort `:30080` + Ingress):** Deterministic binary-search routing (`A0001–A1000 → Shard A`, `A1001–A2000 → Shard B`) backed by Kubernetes Service DNS (`shard-a`, `shard-b`), so routing remains accurate across Pod deletions, scaling, and rolling updates.
- **Stateless Shard Replicas (`Deployment`, 2–6 replicas per shard, HPA):** Inject actual Pod name via Downward API (`REPLICA_ID = metadata.name`) into `x-replica-id` and structured Pino logs.
- **Health Split:** `/healthz` reports pure application liveness (never queries PostgreSQL); `/readyz` verifies both DB reachability and writable primary role (`SELECT NOT pg_is_in_recovery()`), distinguishing application availability from database availability.
- **Stateful PostgreSQL 17 Primary + Streaming Standby (`StatefulSet`, PVCs):** Dedicated `shard-a-db`, `shard-b-db`, and `coordinator-db` StatefulSets with `wal_level=replica`, `synchronous_commit=on`, `max_prepared_transactions=200`, and role-based Services (`*-db-primary` / `*-db-standby`) ensuring **at most one writable DB per shard**.
- **2PC Coordinator (`Deployment`, durable journal):** Persists decisions before Phase 2, runs startup + interval recovery sweeps, and exposes transaction state counts on `/metrics`.
- **Security & Observability:** Default-deny ingress `NetworkPolicy` isolating each shard DB exclusively to its owning shard Pods, plus zero-dependency Prometheus `/metrics` endpoints scraped by an in-cluster Prometheus instance (`:30090`).

---

## Quick Start on Minikube

### 1. Start Minikube with NetworkPolicy (Calico) and Metrics Server

```bash
minikube start --cpus=4 --memory=6144 --cni=calico
minikube addons enable metrics-server
minikube addons enable ingress
```

### 2. Deploy the Full Platform

```bash
make k8s-deploy
```

This builds `ds-banking:0.2.0` inside Minikube's Docker daemon, applies `k8s/overlays/minikube`, labels DB primary/standby Pods, runs the idempotent `banking-bootstrap` Job (migrations + 2,000 seeded accounts at `1000` each = `2,000,000` total), and waits for all Deployments to become Ready.

### 3. Verify Cluster & Database Invariants

```bash
make k8s-status
make k8s-verify
```

### 4. Interact with the Banking API

```bash
export GATEWAY_URL="http://$(minikube ip):30080"

curl -s "${GATEWAY_URL}/v1/status" | jq
curl -s "${GATEWAY_URL}/v1/accounts/A0500/balance" | jq
curl -s -X POST "${GATEWAY_URL}/v1/accounts/A0500/deposits" \
  -H 'content-type: application/json' \
  -H 'idempotency-key: demo-dep-1' \
  -d '{"amount": 50}' | jq
curl -s -X POST "${GATEWAY_URL}/v1/transfers" \
  -H 'content-type: application/json' \
  -H 'idempotency-key: demo-xfer-1' \
  -d '{"from": "A0500", "to": "A1500", "amount": 25}' | jq
```

---

## Running the 7 Required Failure Experiments

All 7 experiments verify actual PostgreSQL balances, money conservation (`SUM(balance)`), `pg_prepared_xacts = 0`, replication state, and `tx_journal` status by ID:

```bash
make k8s-exp1   # 1. Application Pod Failure
make k8s-exp2   # 2. Primary Database Failure & Failover + Rejoin
make k8s-exp3   # 3. Concurrent Local & Cross-Shard 2PC Transactions
make k8s-exp4   # 4. Coordinator Interruption (crash_after_prepare & crash_after_decision)
make k8s-exp5   # 5. Autoscaling Under Load (HPA)
make k8s-exp6   # 6. Rolling Update & Failed-Update Rollback Under Load
make k8s-exp7   # 7. Repeated Client Requests (Idempotency) & NetworkPolicy Verification

# Or run all 7 sequentially:
make k8s-exp-all
```

---

## Publishing to Docker Hub

```bash
docker build -t <your-dockerhub-user>/ds-banking:0.2.0 .
docker push <your-dockerhub-user>/ds-banking:0.2.0
```

Update the image reference in `k8s/overlays/minikube/kustomization.yaml` (via `images:` transformer) or run `kubectl -n banking set image ...`.

---

## Advanced Bonus I (Multi-VM) & Expert Bonus II (Disaster Recovery)

- **Multi-VM Overlay:** `k8s/overlays/multi-vm/` spreads application replicas across workers (`vm2`, `vm3`), scales each DB StatefulSet to 3 replicas (primary + local standby + cross-worker standby), and adds an independent 15-minute `banking-db-backup` `CronJob`.
  ```bash
  make k8s-deploy-multivm
  ```
- **Bonus I (Worker Interruption):** `bash scripts/multi-vm/bonus1-worker-interruption.sh vm2`
- **Bonus II Scenario A (Permanent Worker Loss):** `bash scripts/multi-vm/bonus2-worker-loss-recovery.sh vm2`
- **Bonus II Scenario B (Permanent Control-Plane Loss):** `sudo bash scripts/multi-vm/bonus2-control-plane-recovery.sh /path/to/snapshot.db /path/to/pki.tar.gz <new-cp-ip>`

---

## Repository Layout

- `src/` — TypeScript application code (`gateway`, `shard`, `coordinator`, `bootstrap`, `cli`, `metrics`)
- `k8s/base/` — Core Kubernetes manifests (Namespace, ConfigMaps, Secrets, 3 PostgreSQL StatefulSets, Deployments, Services, Ingress, PDBs, HPAs, NetworkPolicies)
- `k8s/observability/` — Prometheus deployment scraping `/metrics`
- `k8s/overlays/{minikube,multi-vm}/` — Environment overlays (Minikube & 3-VM HA/DR)
- `scripts/k8s/` — Deployment, failover, standby rejoin, invariant verification, and all 7 experiment scripts
- `scripts/multi-vm/` — Bonus I & II multi-VM failure and disaster recovery scripts
- `report.md` / `docs/report.md` — Assignment 3 Technical Report
- `docs/demo-guide.md` — Ordered 20-minute demo walkthrough matching Assignment 3 requirements
