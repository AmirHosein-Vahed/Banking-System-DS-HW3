# Fault-Tolerant Distributed Banking Platform on Kubernetes — Technical Report

**Course:** Distributed Systems — Assignment 3  
**System Version:** 0.2.0  
**Stack:** TypeScript (Node.js 24), Fastify 5, PostgreSQL 17 (Streaming Replication & 2PC), Kubernetes (Minikube & Multi-VM), Prometheus  

---

## 1. Architecture and Kubernetes Deployment

The Assignment 2 sharded, replicated banking platform with Two-Phase Commit (2PC) has been extended for cloud-native deployment on Kubernetes (`namespace: banking`), preserving every ACID and 2PC correctness guarantee under Pod crashes, database failovers, autoscaling, and rolling updates.

```
                         External Client / bankctl
                                     |
                   NodePort (:30080) / NGINX Ingress
                                     v
                  +--------------------------------------+
                  |   Gateway Deployment (2–5 Pods, HPA) |
                  |   ShardMap Binary Search + /metrics  |
                  +----------+----------------+----------+
                             |                |
        local ops (HTTP)     |                |  cross-shard 2PC
                             v                v
          +------------------------+    +------------------------------+
          | Service: shard-a :8080 |    | Service: coordinator :8081   |
          | Deployment (2–6, HPA)  |    | Deployment (1 active Pod)    |
          +-----------+------------+    +-------+--------------+-------+
                      |                         |              |
                      v                         v              v
          +------------------------+    (2PC prepare/commit/abort via
          | shard-a-db-primary     |     shard-a & shard-b Services)
          | StatefulSet (2 Pods)   |                   |
          |  -0 Primary (PVC 1Gi)  |                   v
          |  -1 Standby (PVC 1Gi)  |    +------------------------------+
          +------------------------+    | coordinator-db-primary       |
                                        | StatefulSet (2 Pods + PVCs)  |
          +------------------------+    +------------------------------+
          | Service: shard-b :8080 |
          | Deployment (2–6, HPA)  |
          +-----------+------------+
                      |
                      v
          +------------------------+
          | shard-b-db-primary     |
          | StatefulSet (2 Pods)   |
          |  -0 Primary (PVC 1Gi)  |
          |  -1 Standby (PVC 1Gi)  |
          +------------------------+
```

### 1.1 Kubernetes Resource Topology

| Component | Kind | Replicas | Service / Entry Point | Storage |
| :--- | :--- | :--- | :--- | :--- |
| `gateway` | `Deployment` + `PDB` + `HPA` | 2 (scales 2–5) | `NodePort :30080` & `Ingress (banking.local)` | Stateless |
| `shard-a` | `Deployment` + `PDB` + `HPA` | 2 (scales 2–6) | `ClusterIP shard-a:8080` | Stateless |
| `shard-b` | `Deployment` + `PDB` + `HPA` | 2 (scales 2–6) | `ClusterIP shard-b:8080` | Stateless |
| `coordinator` | `Deployment` (`Recreate`) | 1 | `ClusterIP coordinator:8081` | Stateless (state in DB) |
| `shard-a-db` | `StatefulSet` | 2 (3 in Multi-VM) | `shard-a-db-headless`, `shard-a-db-primary`, `shard-a-db-standby` | 1Gi PVC per Pod |
| `shard-b-db` | `StatefulSet` | 2 (3 in Multi-VM) | `shard-b-db-headless`, `shard-b-db-primary`, `shard-b-db-standby` | 1Gi PVC per Pod |
| `coordinator-db` | `StatefulSet` | 2 (3 in Multi-VM) | `coordinator-db-headless`, `coordinator-db-primary`, `coordinator-db-standby` | 1Gi PVC per Pod |
| `banking-bootstrap` | `Job` | 1 (completion) | Connects to primary DB Services | Idempotent schema + seed |
| `prometheus` | `Deployment` | 1 | `NodePort :30090` | Ephemeral TSDB (2d) |

### 1.2 How Shard-Aware Routing Survives Pod Changes

In Assignment 2, `config/shard-map.yaml` listed static container hostnames (`shard-a-1`, `shard-a-2`). In Kubernetes, Pod names and IP addresses change continuously due to self-healing, HPA scaling, and rolling updates.

1. **Service-Backed Shard Map (`k8s/base/configmaps.yaml`):** `shard-map-config` maps Shard A (`A0001–A1000`) to `http://shard-a.banking.svc.cluster.local:8080` and Shard B (`A1001–A2000`) to `http://shard-b.banking.svc.cluster.local:8080`. Kubernetes `EndpointSlice` and `kube-proxy` automatically add new Ready Pods and remove terminating or unready Pods from each shard Service without requiring any shard-map reload.
2. **Dynamic Pod Identity Propagation:** Each shard Pod receives `REPLICA_ID` from the Kubernetes Downward API (`metadata.name`) and returns it in `x-replica-id`. `ShardClient` (`src/modules/routing/adapters/shard-client.ts`) propagates the actual serving Pod's `x-replica-id` and `x-app-version` back to the client, preserving per-Pod observability while routing through Services.
3. **Strict Shard Isolation:** `ShardMap.resolve()` performs $O(\log N)$ binary search and never falls back to another shard. If a shard has zero Ready Pods, the gateway returns `503 SHARD_UNAVAILABLE`.

---

## 2. Shard Distribution and Service Communication

- **Client → Gateway:** External requests enter via `NodePort :30080` or NGINX `Ingress` (`banking.local`) and load-balance across Ready `gateway` Pods.
- **Local Operations (Balance, Deposit, Withdraw, Same-Shard Transfer):** Gateway resolves account ownership via `ShardMap` and forwards the request with `x-internal-token`, `x-request-id`, and `idempotency-key` to `shard-a:8080` or `shard-b:8080`. The serving shard Pod executes a single ACID PostgreSQL transaction on `shard-*-db-primary:5432` using sorted `SELECT ... FOR UPDATE` locks, conditional debit (`balance >= amount`), ledger append, and advisory-locked idempotency (`client_requests`).
- **Cross-Shard Transfers (2PC):** Gateway forwards to `coordinator:8081`. The coordinator persists an `INIT` record in `coordinator-db-primary`, executes Phase 1 (`PREPARE TRANSACTION` in deterministic order `[toShard, fromShard]`) via `shard-a` and `shard-b` Services, durably writes `COMMIT_DECIDED` or `ABORT_DECIDED` to `tx_journal`, and drives Phase 2 (`COMMIT PREPARED` / `ROLLBACK PREPARED`) until all participants acknowledge.

---

## 3. Database Replication, Persistence, and Failover

### 3.1 Streaming Replication and Persistence

Each database tier (`shard-a-db`, `shard-b-db`, `coordinator-db`) runs as an `OrderedReady` `StatefulSet` backed by per-Pod `PersistentVolumeClaim`s (`1Gi`, `PGDATA=/var/lib/postgresql/data/pgdata`), ensuring committed data survives Pod deletion and rescheduling.

- **PostgreSQL 17 Configuration:** Every instance runs with `max_prepared_transactions=200`, `synchronous_commit=on`, `wal_level=replica`, `max_wal_senders=10`, `max_replication_slots=10`, `hot_standby=on`, and `wal_keep_size=256MB`.
- **Automated Standby Bootstrap:** Pod ordinal `0` initializes the database and creates the `replicator` role (`01-init-replication.sh`). Ordinal `>= 1` detects an empty `$PGDATA`, waits for ordinal `0` via `pg_isready`, runs `pg_basebackup -Fp -Xs -P -R` (writing `standby.signal` and `primary_conninfo`), and starts as a hot standby streaming WAL continuously. On subsequent Pod restarts with existing `$PGDATA`, PostgreSQL resumes directly from its PVC without re-cloning.

### 3.2 Split-Brain-Safe Failover and Standby Rejoin

To enforce the invariant **at most one writable DB per shard**:

1. **Role-Based Service Selectors:** `*-db-primary` selects `app=<sts>, db-role=primary`; `*-db-standby` selects `app=<sts>, db-role=standby`. Only one Pod carries `db-role=primary`.
2. **Fence-Before-Promote (`scripts/k8s/failover-db.sh`):**
   - Step 1: Remove `db-role=primary` from the failed/old primary (relabeling it `db-role=fenced`) and stop its PostgreSQL process if reachable.
   - Step 2: Promote the selected standby (`SELECT pg_promote(true, 30)`).
   - Step 3: Poll `SELECT pg_is_in_recovery()` until it returns `f` (writable).
   - Step 4: Label the promoted Pod `db-role=primary` and assert `count(db-role=primary) == 1`.
3. **Read-Only Guard in Application Readiness:** Both `shard` and `coordinator` `/readyz` endpoints execute `SELECT NOT pg_is_in_recovery() AS is_primary`. Any Pod inadvertently connected to a read-only standby immediately returns `503 { database: "read_only" }` and is evicted from Service traffic until it reconnects to the writable primary.
4. **Standby Rebuild (`scripts/k8s/rejoin-standby.sh`):** Re-clones the fenced former primary from the active primary via `pg_basebackup -R`, restarts it cleanly as a hot standby, and restores `db-role=standby`.

---

## 4. Failure Handling, Self-Healing, and Transaction Recovery

- **Application vs. Database Availability:**
  - `/healthz` (Kubernetes `livenessProbe`) checks only the Node.js event loop and never queries PostgreSQL. If a shard database temporarily fails over, Kubernetes does **not** crash-loop healthy application Pods.
  - `/readyz` (Kubernetes `readinessProbe`) verifies database connectivity, writable primary status (`NOT pg_is_in_recovery()`), and non-draining state. Unhealthy or DB-disconnected Pods are immediately removed from Service endpoints.
- **Graceful In-Flight Request Draining:** On `SIGTERM`, `gateway`, `shard`, and `coordinator` set `shuttingDown = true` (flipping `/readyz` to `503`), execute a `preStop: sleep 5` hook alongside `SHUTDOWN_DRAIN_MS=5000` so `kube-proxy` updates Endpoints before Fastify stops accepting new connections, and then call `app.close()` to drain all in-flight HTTP requests before closing PostgreSQL pools.
- **Coordinator Crash Recovery:** `coordinator` runs with `strategy: Recreate` (preventing concurrent active coordinators). On startup, it runs `service.resolveOnce()` before `/readyz` returns `200`, and repeats recovery sweeps every `RESOLVER_INTERVAL_MS` (5s):
  - Transactions interrupted before a durable decision (`INIT` / `PREPARING`) are aborted (`ROLLBACK PREPARED`) under presumed abort.
  - Transactions interrupted after `COMMIT_DECIDED` are replayed forward (`COMMIT PREPARED`) until all participants acknowledge.
  - Clients can query uncertain transactions at any time via `GET /v1/transactions/:txId`.

---

## 5. Autoscaling and Rolling Updates

### 5.1 Resource Budgets and HPA (`k8s/base/hpa.yaml`)

| Workload | CPU Request / Limit | Memory Request / Limit | HPA Target | Min / Max Replicas |
| :--- | :--- | :--- | :--- | :--- |
| `shard-a`, `shard-b` | `100m` / `500m` | `128Mi` / `256Mi` | 50% CPU utilization | 2 / 6 |
| `gateway` | `100m` / `500m` | `128Mi` / `256Mi` | 60% CPU utilization | 2 / 5 |
| `coordinator` | `100m` / `500m` | `128Mi` / `256Mi` | Fixed (single active) | 1 |
| PostgreSQL DBs | `100m` / `500m` | `192Mi` / `512Mi` | StatefulSet | 2 (3 in Multi-VM) |

Scale-up stabilization is set to `15s` (up to +2 Pods per 30s) and scale-down stabilization to `60s` (at most -1 Pod per 60s), preventing thrashing while allowing rapid scaling under burst load. Because shard Pods are completely stateless and PostgreSQL serializes conflicting account writes via row locks and idempotency keys, banking correctness is invariant to replica count changes.

### 5.2 Rolling Updates and Rollback

Stateless Deployments (`gateway`, `shard-a`, `shard-b`) use `RollingUpdate` with `maxUnavailable: 0`, `maxSurge: 1`, and `PodDisruptionBudget (minAvailable: 1)`. Combined with `preStop` draining and `/readyz` gating:
- A healthy rollout (`kubectl -n banking set env deployment/shard-a APP_VERSION=0.2.1`) brings up new Ready Pods before terminating old Pods, verified via `x-shard-version`.
- A broken rollout (e.g., invalid image tag) leaves the surge Pod unready while all existing replicas continue serving 100% of traffic; `kubectl -n banking rollout undo deployment/shard-a` cleanly restores the previous revision.

---

## 6. Security and Observability

### 6.1 Enforced NetworkPolicy Restrictions (`k8s/base/network-policies.yaml`)

A `default-deny-ingress` policy blocks all Pod-to-Pod ingress in `namespace: banking` unless explicitly permitted:
- `gateway:8080`: accepts external NodePort/Ingress traffic and Prometheus scrapes.
- `shard-a:8080` / `shard-b:8080`: accepts traffic **only** from `gateway`, `coordinator`, and `prometheus`.
- `coordinator:8081`: accepts traffic **only** from `gateway` and `prometheus`.
- `shard-a-db:5432`: accepts traffic **only** from `shard-a`, `shard-a-db` (replication), `bootstrap`, and `db-backup`. Crucially, `shard-b`, `gateway`, `coordinator`, and rogue Pods are **blocked** from reaching `shard-a-db` (and symmetrically for `shard-b-db` and `coordinator-db`).

All sensitive credentials (`INTERNAL_TOKEN`, PostgreSQL passwords, DB URLs) are stored in Kubernetes `Secret` (`banking-secrets`); non-sensitive tuning lives in `ConfigMap` (`banking-config`, `shard-map-config`).

### 6.2 Logs and Prometheus Metrics

- **Structured Logs (Pino JSON):** Every request and recovery event logs `service`, `shard`, `replica` (Pod name), `version`, `requestId`, `action`, `account`, `statusCode`, and `latencyMs`.
- **Prometheus Metrics (`/metrics` + `k8s/observability/prometheus.yaml`):** Zero-dependency Prometheus 0.0.4 exposition on `gateway`, `shard-a`, `shard-b`, and `coordinator`, tracking:
  - `http_requests_total{service,method,route,status}`
  - `http_request_duration_seconds` (histogram)
  - `http_requests_in_flight{service}`
  - `banking_db_available{service,shard}` and `banking_db_writable{service,shard}`
  - `banking_gateway_shard_healthy_replicas{shard}`
  - `banking_coordinator_transactions_by_state{state}` and `banking_coordinator_recovery_sweeps_total{result,reason}`

---

## 7. Failure Experiments and Verification Methodology

All 7 required experiments are automated under `scripts/k8s/experiments/` and invoke `scripts/k8s/verify-state.sh`, which checks PostgreSQL directly (never relying solely on HTTP 200 or Pod status):
- `SELECT count(*), sum(balance), min(balance) FROM accounts` across both shards (exact account count = 2,000, `min >= 0`, exact money conservation).
- `SELECT count(*) FROM pg_prepared_xacts` == `0` on both shards.
- `SELECT count(*) FROM tx_journal WHERE state NOT IN ('COMMITTED','ABORTED')` == `0` on `coordinator-db`.
- `SELECT pg_is_in_recovery()` confirming **exactly 1** writable primary per StatefulSet and active streaming standbys in `pg_stat_replication`.

| # | Experiment Script | Injected Failure / Workload | Observed Behavior & DB-State Proof |
| :--- | :--- | :--- | :--- |
| 1 | `01-app-pod-failure.sh` | Force-delete a `shard-a` Pod (`--grace-period=0 --force`) during 60 concurrent deposits | Surviving replica continues serving; K8s recreates Pod; DB `balance(A0101) == initial + succeeded_200` and total money conserved. |
| 2 | `02-primary-db-failure.sh` | Commit marker deposit, verify replication on standby, fence & fail over `shard-a-db-0 → shard-a-db-1`, write post-failover deposit, rejoin old primary | Standby holds exact pre-failover deposit; post-failover write commits on promoted primary; exactly 1 writable DB; redundancy restored. |
| 3 | `03-concurrent-transactions.sh` | 80 opposing same-shard transfers + 60 opposing cross-shard 2PC transfers concurrently | Zero deadlocks (ordered locks); exact pairwise and global money conservation (`SUM(balance) == initial_total`); zero leaked prepared xacts. |
| 4 | `04-coordinator-interruption.sh` | Inject `FAULTS=crash_after_prepare` (Scenario A) and `FAULTS=crash_after_decision` (Scenario B), then clear faults for K8s restart | Scenario A resolves to `ABORTED` (balances unchanged); Scenario B resolves to `COMMITTED` (exact debit/credit applied); `pg_prepared_xacts == 0`. |
| 5 | `05-autoscaling-under-load.sh` | Sustained concurrent read + deposit load (5,200 requests) against `shard-a` | `shard-a-hpa` observes CPU > 50% via `metrics-server` and scales replicas above 2; DB balance matches exact committed deposits. |
| 6 | `06-rolling-update-under-load.sh` | Roll out `APP_VERSION=0.2.1` under 80 concurrent deposits, then deploy broken image tag and execute `kubectl rollout undo` | Zero dropped writes during healthy rollout (`x-shard-version: 0.2.1`); `maxUnavailable: 0` keeps service up during broken surge; rollback restores clean state with exact DB balances. |
| 7 | `07-repeated-requests-and-security.sh` | 5× identical deposit retries + 5× identical cross-shard transfer retries with same `Idempotency-Key`; TCP probe from `shard-a` to `shard-a-db` vs `shard-b-db` | Exactly 1 balance mutation and 1 `tx_journal` row; `shard-a → shard-a-db:5432` `ALLOWED`, `shard-a → shard-b-db:5432` `BLOCKED` by `NetworkPolicy`. |

> **Reproducing Live Evidence:** Run `make k8s-deploy && make k8s-exp-all` on Minikube (`--cni=calico` + `metrics-server`). Each experiment saves full stdout logs and JSON load outputs into `artifacts/k8s-<timestamp>-<experiment>/`.

---

## 8. Advanced Bonus I & Expert Bonus II: Multi-VM Cluster and Disaster Recovery

### 8.1 Multi-VM Architecture (`k8s/overlays/multi-vm/`)

- **Cluster Topology:** 3 VMs bootstrapped via `kubeadm` + Calico CNI (`vm1`: control plane with periodic `etcd` snapshots + off-host PKI backup; `vm2` & `vm3`: worker nodes).
- **Workload Spreading (`spread-patch.yaml`):** `topologySpreadConstraints` (`topologyKey: kubernetes.io/hostname`, `maxSkew: 1`) spread `gateway`, `shard-a`, and `shard-b` Pods across both workers.
- **3-Replica Database HA (`db-ha-patch.yaml`) & Independent Backups (`backup-cronjob.yaml`):** Each shard DB and coordinator DB runs 3 replicas (primary + local standby + cross-worker standby on the opposite worker with independent local PVC storage), complemented by a 15-minute `banking-db-backup` `CronJob` executing `pg_dump -Fc` to an independent backup PVC.

### 8.2 Worker Interruption (Bonus I) & Permanent VM Loss (Bonus II)

- **Bonus I (`scripts/multi-vm/bonus1-worker-interruption.sh <worker>`):** Cordons the interrupted worker, fences any primary DB Pod hosted on it, promotes the surviving cross-worker standby on the healthy worker, and runs `verify-state.sh` to prove zero split-brain and intact balances.
- **Bonus II Scenario A — Permanent Worker Loss (`scripts/multi-vm/bonus2-worker-loss-recovery.sh <dead-worker>`):** Fences dead primary Pods, promotes surviving cross-worker standbys, removes dead Pods/orphaned local PVCs/node entry, lets the coordinator's recovery sweep resolve any interrupted 2PC transfers, and rebuilds standby redundancy on surviving/replacement worker capacity.
- **Bonus II Scenario B — Permanent Control-Plane Loss (`scripts/multi-vm/bonus2-control-plane-recovery.sh`):** Restores `/etc/kubernetes/pki` and `/var/lib/etcd` from off-host `etcdctl snapshot save` backups on a replacement VM (or promoted worker), re-initializes the control plane with `kubeadm init --ignore-preflight-errors=DirAvailable--var-lib-etcd`, reconnects workers, proves Kubernetes can schedule and manage Pods again, and verifies all database and 2PC invariants via `verify-state.sh`.

---

## 9. Limitations and Trade-Offs

1. **Controlled vs. Fully Automatic DB Failover:** Failover is orchestrated via an explicit fence-before-promote script (`failover-db.sh`) rather than an autonomous Raft/Patroni operator. This eliminates accidental split-brain in small 2-worker clusters at the cost of manual/scripted failover latency (seconds).
2. **Asynchronous vs. Synchronous Standby Replication:** Default streaming replication (`synchronous_commit=on` locally, asynchronous WAL shipping to standby) minimizes commit latency while keeping standby lag in the millisecond range. Enabling `synchronous_standby_names = '*'` guarantees zero RPO on sudden primary disk loss at the cost of blocking writes when no standby is connected (consistent with the rule that unavailability is preferred over incorrectness).
3. **Single Active Coordinator:** The coordinator runs as 1 active Pod (`strategy: Recreate`) backed by replicated `coordinator-db`. Brief coordinator unavailability during restarts causes temporary blocking of new cross-shard transfers while preserving strict 2PC safety and automatic recovery on restart.
