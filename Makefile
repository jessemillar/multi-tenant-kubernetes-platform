# Interface to the platform. Anything that drives the cluster lives in
# scripts/ and is called from a one-line target here. Targets that only guard
# their arguments and write a tenant file stay inline, which is why onboard
# and offboard are the long ones.

# Pinned component versions. Plain KEY=value, so it parses as Make syntax here
# and can be sourced by scripts/ too.
include platform/config.env

CLUSTER      ?= platform
KIND_CONFIG  := platform/kind/cluster.yaml
CERT_DIR     := .local/certs

.DEFAULT_GOAL := help

.PHONY: help up down certs cluster rbac admission cilium keycloak argocd refresh kubeconfig onboard offboard status verify watch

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
#
# The admission policies are API objects on the same footing, and must precede
# argocd for the same class of reason. A CDE tenant's pod created before the
# policy exists is admitted without the nodeSelector, lands wherever the
# scheduler likes, and reports Running. Nothing later moves it, and nothing
# reports it, so the only symptom is cardholder data on an unreserved node.
up: certs cluster rbac admission cilium keycloak argocd ## Bring the whole platform up from scratch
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

admission: ## Apply the admission policies that pin CDE workloads
	kubectl apply -f platform/admission/

cilium: ## Install the CNI that actually enforces NetworkPolicy
	helm repo add cilium https://helm.cilium.io/ >/dev/null
	helm repo update cilium >/dev/null
	helm upgrade --install cilium cilium/cilium \
		--version $(CILIUM_VERSION) \
		--namespace kube-system \
		-f platform/cilium/values.yaml \
		--wait --timeout 5m

argocd: ## Install Argo CD and the tenant ApplicationSet
	./scripts/install-argocd.sh

refresh: ## Re-read tenants/ now instead of on the next poll
# Named for what it is in Argo CD's own vocabulary. A *sync* applies desired
# state to live state, and this does not do that. It tells Argo CD to re-read
# git. The Applications then sync themselves, because their sync policy is
# automated, which is why the outcome looks like a sync from outside.
#
# Two annotations, because there are two loops and a tenant change can land in
# either. The ApplicationSet's git generator notices a file added or removed.
# Each Application notices its own values file changing, and nothing the
# generator does will prompt it: the generator passes only the tenant name and
# references the values file by path, so flipping `cde` renders a
# byte-identical Application and leaves the generator with nothing to do.
# Annotating only the ApplicationSet made onboarding fast and left an edit to
# an existing tenant waiting out its reconciliation interval, which is
# timeout.reconciliation plus jitter in argocd-cm, 120 to 180 seconds here.
#
# The Applications are selected by the label the ApplicationSet stamps on
# them, so there is no list of tenants to keep in step. A selector matching
# nothing exits 0, so this is safe before the first tenant exists.
#
# refresh=hard rather than normal, which also drops the repo-server's cached
# manifests for the revision. normal is enough whenever the commit SHA
# changed, and hard is also right after a force-push that reused one.
#
# Measured on this cluster: an onboard takes 132 seconds unprompted and under
# 5 with this, and a values edit took 144 seconds unprompted.
#
# Only useful because nothing can call into a laptop. In production a webhook
# from the git provider does this on every push and the delay disappears, so
# this target stands in for infrastructure rather than solving a real problem.
#
# Not a break-glass tool, despite looking like one. It makes the cluster match
# git sooner. It cannot help when you need the cluster to stop matching git,
# which is what an emergency usually is. See docs/design.md.
	kubectl -n argocd annotate applicationset tenants \
		argocd.argoproj.io/application-set-refresh=true --overwrite
	kubectl -n argocd annotate app -l platform.local/managed-by=platform \
		argocd.argoproj.io/refresh=hard --overwrite

keycloak: ## Deploy the identity provider
	./scripts/install-keycloak.sh

# USER_NAME rather than USER: make imports the environment, and the shell
# already exports USER, so $(USER) would silently resolve to your login name
# instead of being empty and tripping the guard below.
kubeconfig: ## Write a tenant kubeconfig, e.g. make kubeconfig USER_NAME=mike
	@test -n "$(USER_NAME)" || { echo "Usage: make kubeconfig USER_NAME=mike"; exit 1; }
	./scripts/gen-kubeconfig.sh $(USER_NAME)

# Onboarding and offboarding own tenants/<name>.yaml and nothing else.
# Neither touches the cluster. Argo CD watches that directory and reconciles
# whatever is committed there, so the commit is what onboards or offboards a
# tenant, and these targets only write or delete the file it acts on.
#
# That split is the point rather than a limitation. The record of who granted
# someone access, and when, lives in a reviewed pull request, which is the
# change-control evidence PCI DSS 6.5.1 expects, rather than in a kubectl
# session nobody captured.
onboard: ## Onboard a tenant, e.g. make onboard TENANT=globex
	@test -n "$(TENANT)" || { echo "Usage: make onboard TENANT=<name>"; exit 1; }
	@test ! -f tenants/$(TENANT).yaml \
		|| { echo "tenants/$(TENANT).yaml already exists."; exit 1; }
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
# Writes the file and stops, mirroring offboard. Argo CD owns the cluster;
# these targets own the file, and the commit is what actually onboards.
#
# Running `helm install` here instead would put the same resources under two
# owners. Argo CD would report the tenant OutOfSync forever, or quietly
# revert whatever Helm set, depending on which got there last.
#
# One line is a complete tenant: everything else takes the defaults in
# charts/tenant/values.yaml. Edit the file before committing to set `cde:
# true`, a larger quota, or cross-tenant network access.
	@printf '# Tenant: %s\n#\n# Onboarding is this file existing. Offboarding is deleting it.\n\nname: %s\n' \
		"$(TENANT)" "$(TENANT)" > tenants/$(TENANT).yaml
	@echo "Wrote tenants/$(TENANT).yaml, taking every default."
	@echo "Edit it first for cardholder data (cde: true), a different quota,"
	@echo "or cross-tenant network access. See charts/tenant/values.yaml."
	@echo
	@git status --short tenants/ || true
	@echo
	@echo "Nothing has changed in the cluster yet. Commit and push to onboard:"
	@echo "    git add tenants/$(TENANT).yaml && git commit -m 'Onboard $(TENANT)' && git push"

offboard: ## Offboard a tenant by deleting its file, e.g. make offboard TENANT=globex
	@test -n "$(TENANT)" || { echo "Usage: make offboard TENANT=<name>"; exit 1; }
	@test -f tenants/$(TENANT).yaml \
		|| { echo "No tenants/$(TENANT).yaml. Nothing to offboard."; exit 1; }
# Deletes the file and stops, deliberately touching nothing in the cluster.
#
# `helm uninstall` is the obvious thing and is actively wrong once Argo CD is
# syncing: the resources would go, Argo CD would recreate them on the next
# pass, and the command would have reported success. Appearing to work is
# worse than doing nothing.
#
# The commit is what offboards the tenant, which is also what makes it
# reviewable and leaves a record of who removed it.
#
# The Keycloak group is not removed, and that is not an omission. Access ends
# the moment Argo CD prunes the RoleBinding, because authorization is
# evaluated on every request; the group is left inert. Removing it belongs to
# whoever runs the identity provider, who needs no cluster access, and
# keeping that split is the point of the model. See docs/design.md.
	rm tenants/$(TENANT).yaml
	@echo
	@git status --short tenants/ || true
	@echo
	@echo "Nothing has changed in the cluster yet. Commit and push to offboard:"
	@echo "    git commit -am 'Offboard $(TENANT)' && git push"
	@echo
	@echo "Then remove the tenant-$(TENANT) group in Keycloak."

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
	@watch -n1 ./scripts/watch.sh
