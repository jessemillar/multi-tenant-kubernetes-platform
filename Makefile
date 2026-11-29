# Interface to the platform. Targets stay thin on purpose: anything that grows
# past a couple of commands belongs in scripts/ and gets called from here.

# Pinned component versions. Plain KEY=value, so it parses as Make syntax here
# and can be sourced by scripts/ too.
include platform/config.env

CLUSTER      ?= platform
KIND_CONFIG  := platform/kind/cluster.yaml
CERT_DIR     := .local/certs

.DEFAULT_GOAL := help

.PHONY: help up down certs cluster rbac cilium keycloak kubeconfig onboard offboard status verify watch

help: ## Show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

# Order matters and is not incidental. Certificates must exist before the
# cluster, because the API server mounts the CA at creation time. Cilium must
# precede Keycloak, because without a CNI no pod can get an IP. The shared
# ClusterRoles are only API objects, so they need the API server and nothing
# else, but they must exist before any tenant is onboarded: the tenant chart
# renders RoleBindings that reference them, and a RoleBinding pointing at a
# missing ClusterRole is accepted without error and grants nothing.
up: certs cluster rbac cilium keycloak ## Bring the whole platform up from scratch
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
	kind create cluster --config $(KIND_CONFIG) --image $(KIND_NODE_IMAGE)

rbac: ## Apply the shared platform ClusterRoles
	kubectl apply -f platform/rbac/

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

# Onboarding and offboarding act on the cluster. They deliberately do not
# write or delete tenants/<name>.yaml: that file is the tenant, authored by a
# human and reviewed in a pull request, which is where the change-control
# record for granting someone access has to live.
#
# Once the ApplicationSet exists these become redundant: onboarding will be a
# merged pull request adding tenants/<name>.yaml, and offboarding will be
# deleting it, with Argo CD pruning whatever the file produced. They stay as
# the direct path for local work and because the demo should not depend on a
# git round trip.
onboard: ## Onboard a tenant, e.g. make onboard TENANT=globex
	@test -n "$(TENANT)" || { echo "Usage: make onboard TENANT=<name>"; exit 1; }
	@test -f tenants/$(TENANT).yaml \
		|| { echo "No tenants/$(TENANT).yaml. A tenant is that file."; exit 1; }
# The link between a tenant file and the realm is a naming convention that
# nothing enforces. Onboard a tenant whose group has no members and every
# resource is created correctly, the RoleBinding is valid, and not one person
# can reach the namespace. No error is raised anywhere, which makes it the
# worst kind of failure: it looks like success.
#
# Checking for a member rather than for the group, because an empty group
# fails in exactly the same way and looks just as healthy.
#
# Only covers the default group name. A tier that sets `group:` explicitly is
# not checked, which is the known limit of a cheap check.
	@jq -e --arg g "/tenant-$(TENANT)" \
		'[.users[]? | select(.groups[]? == $$g)] | length > 0' \
		platform/keycloak/realm-platform.json >/dev/null \
		|| { echo "No user belongs to realm group 'tenant-$(TENANT)'."; \
		     echo "Onboarding would succeed and nobody could use the namespace."; \
		     echo "Add the group and a member to platform/keycloak/realm-platform.json."; \
		     exit 1; }
	helm upgrade --install $(TENANT) charts/tenant -f tenants/$(TENANT).yaml

offboard: ## Remove a tenant's resources, e.g. make offboard TENANT=globex
	@test -n "$(TENANT)" || { echo "Usage: make offboard TENANT=<name>"; exit 1; }
	helm uninstall $(TENANT)
	@echo
	@echo "Cluster resources removed. tenants/$(TENANT).yaml still exists, and"
	@echo "deleting it is the real offboarding: under Argo CD that deletion is"
	@echo "what triggers the prune, and it leaves a reviewable record of who"
	@echo "removed the tenant and when."
	@echo
	@echo "The shared platform:tenant ClusterRole is untouched. It belongs to"
	@echo "the platform, not to any one tenant."

# Asserts rather than reports: exits non-zero if anything is wrong, so it is
# usable as a gate. Distinct from `verify`, which tests whether tenant
# isolation is actually enforced rather than whether the platform is running.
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
