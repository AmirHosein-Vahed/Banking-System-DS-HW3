SHELL := /bin/bash
COMPOSE := docker compose -f deploy/compose.yaml
K8S_NS := banking

.PHONY: up down reset logs ps build test test-integration typecheck lint bootstrap cli \
        exp1 exp2 exp3 exp4 exp5 exp6 exp7 exp-all \
        k8s-deploy k8s-deploy-multivm k8s-status k8s-verify k8s-clean \
        k8s-failover-a k8s-failover-b k8s-failover-coord \
        k8s-exp1 k8s-exp2 k8s-exp3 k8s-exp4 k8s-exp5 k8s-exp6 k8s-exp7 k8s-exp-all

up:
	$(COMPOSE) up -d --build

down:
	$(COMPOSE) down

reset:
	$(COMPOSE) down -v
	$(COMPOSE) up -d --build

logs:
	$(COMPOSE) logs -f

ps:
	$(COMPOSE) ps

build:
	npm run build

typecheck:
	npm run typecheck

test:
	npm test

test-integration:
	npm run test:integration

lint:
	npm run lint

bootstrap:
	$(COMPOSE) run --rm bootstrap

cli:
	$(COMPOSE) run --rm client $(ARGS)

exp1:
	bash scripts/experiments/01-shard-distribution.sh

exp2:
	bash scripts/experiments/02-replica-distribution.sh

exp3:
	bash scripts/experiments/03-concurrent-clients.sh

exp4:
	bash scripts/experiments/04-replica-failover.sh

exp5:
	bash scripts/experiments/05-transfers.sh

exp6:
	bash scripts/experiments/06-coordinator-recovery.sh

exp7:
	bash scripts/experiments/07-concurrent-transfers.sh

exp-all:
	bash scripts/experiments/run-all.sh

# --- Assignment 3: Kubernetes (Minikube & Multi-VM) targets ---

k8s-deploy:
	bash scripts/k8s/deploy.sh

k8s-deploy-multivm:
	K8S_OVERLAY=k8s/overlays/multi-vm bash scripts/k8s/deploy.sh

k8s-status:
	kubectl -n $(K8S_NS) get pods,svc,statefulsets,pvc,hpa,networkpolicies -o wide

k8s-verify:
	bash scripts/k8s/verify-state.sh

k8s-failover-a:
	bash scripts/k8s/failover-db.sh shard-a-db

k8s-failover-b:
	bash scripts/k8s/failover-db.sh shard-b-db

k8s-failover-coord:
	bash scripts/k8s/failover-db.sh coordinator-db

k8s-clean:
	kubectl delete namespace $(K8S_NS) --ignore-not-found

k8s-exp1:
	bash scripts/k8s/experiments/01-app-pod-failure.sh

k8s-exp2:
	bash scripts/k8s/experiments/02-primary-db-failure.sh

k8s-exp3:
	bash scripts/k8s/experiments/03-concurrent-transactions.sh

k8s-exp4:
	bash scripts/k8s/experiments/04-coordinator-interruption.sh

k8s-exp5:
	bash scripts/k8s/experiments/05-autoscaling-under-load.sh

k8s-exp6:
	bash scripts/k8s/experiments/06-rolling-update-under-load.sh

k8s-exp7:
	bash scripts/k8s/experiments/07-repeated-requests-and-security.sh

k8s-exp-all:
	bash scripts/k8s/experiments/run-all.sh
