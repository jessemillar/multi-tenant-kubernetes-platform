# Interface to the platform. Targets stay thin on purpose: anything that grows
# past a couple of commands belongs in scripts/ and gets called from here.

# Pinned component versions. Plain KEY=value, so it parses as Make syntax here
# and can be sourced by scripts/ too.
include platform/config.env

CLUSTER      ?= platform
KIND_CONFIG  := platform/kind/cluster.yaml
CERT_DIR     := .local/certs

.DEFAULT_GOAL := help

.PHONY: help up down certs cluster cilium keycloak kubeconfig status verify watch

help: ## Show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

# Order matters and is not incidental. Certificates must exist before the
# cluster, because the API server mounts the CA at creation time. Cilium must
# precede Keycloak, because without a CNI no pod can get an IP.
up: certs cluster cilium keycloak ## Bring the whole platform up from scratch
	@echo
	@echo "Platform is up. Generate a tenant kubeconfig with:"
	@echo "    make kubeconfig USER_NAME=mike"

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

keycloak: ## Deploy the identity provider
	./scripts/install-keycloak.sh

# USER_NAME rather than USER: make imports the environment, and the shell
# already exports USER, so $(USER) would silently resolve to your login name
# instead of being empty and tripping the guard below.
kubeconfig: ## Write a tenant kubeconfig, e.g. make kubeconfig USER_NAME=mike
	@test -n "$(USER_NAME)" || { echo "Usage: make kubeconfig USER_NAME=mike"; exit 1; }
	./scripts/gen-kubeconfig.sh $(USER_NAME)

# Asserts rather than reports: exits non-zero if anything is wrong, so it is
# usable as a gate. Distinct from `verify`, which will test that tenant
# isolation is actually enforced rather than that the platform is running.
status: ## Check that the platform is healthy
	@./scripts/health-check.sh

# `status` answers "is the platform running". This answers "is tenant
# isolation actually enforced", which is the question that matters.
verify: ## Prove tenant isolation holds, e.g. make verify TENANT=compycore
	@./scripts/verify.sh $(or $(TENANT),compycore)

# Run in a second pane during `make up`. Nodes stay NotReady until Cilium is
# running, because Kubernetes will not call a node ready while nothing can
# give its pods an IP. Connection errors in the first minute are expected:
# kind is still building the nodes and there is no API server to ask yet.
watch: ## Follow the cluster coming up, in a second pane
	@watch -n1 'kubectl get nodes; echo; kubectl get pods -A'
