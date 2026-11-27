# Interface to the platform. Targets stay thin on purpose: anything that grows
# past a couple of commands belongs in scripts/ and gets called from here.

# Pinned component versions. Plain KEY=value, so it parses as Make syntax here
# and can be sourced by scripts/ too.
include platform/versions.env

CLUSTER      ?= platform
KIND_CONFIG  := platform/kind/cluster.yaml
CERT_DIR     := .local/certs

.DEFAULT_GOAL := help

.PHONY: help up down certs cluster cilium status

help: ## Show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

up: certs cluster cilium ## Bring the whole platform up from scratch
	@echo
	@echo "Platform is up."

down: ## Tear the cluster down
	kind delete cluster --name $(CLUSTER)
	@echo
	@echo "Cluster deleted. The /etc/hosts entry was left in place:"
	@echo "    127.0.0.1 keycloak.platform.local"
	@echo "Remove it by hand if you are done with this project."

certs: ## Generate the CA and Keycloak server certificate
	./scripts/gen-certs.sh

cluster: ## Create the kind cluster (requires certs)
	@test -f $(CERT_DIR)/ca.crt || { \
		echo "Missing $(CERT_DIR)/ca.crt. Run 'make certs' first."; \
		echo "The API server mounts it at creation time, so it has to exist up front."; \
		exit 1; \
	}
	kind create cluster --config $(KIND_CONFIG)

cilium: ## Install the CNI that actually enforces NetworkPolicy
	helm repo add cilium https://helm.cilium.io/ >/dev/null
	helm repo update cilium >/dev/null
	helm upgrade --install cilium cilium/cilium \
		--version $(CILIUM_VERSION) \
		--namespace kube-system \
		-f platform/cilium/values.yaml \
		--wait --timeout 5m

status: ## Show cluster and platform health
	@echo "=== nodes ==="
	@kubectl get nodes
	@echo
	@echo "=== cilium ==="
	@cilium-cli status --wait --wait-duration 1m
