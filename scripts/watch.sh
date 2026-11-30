#!/usr/bin/env bash
#
# One frame of `make watch`. Invoked repeatedly by watch(1), so it stays fast
# and prints rather than asserts.
#
# Ordered deliberately. The pod list is long enough to push everything else
# off a short terminal, so the things actually being waited on go above it:
# nodes during bring-up, Applications and namespaces during onboarding.
#
# No `set -e`. Every section below is expected to fail at some point during a
# normal bring-up, and a watch pane that exits on the first error is useless
# exactly when it is most wanted.

set -uo pipefail

# Prints a command's output, or a placeholder when there is none.
#
# Exit status is not usable for this. `kubectl get` with a label selector
# that matches nothing writes "No resources found" to stderr and exits zero,
# so `cmd || echo none` never fires and the section renders blank with no
# explanation. Before Argo CD is installed the same command fails loudly
# instead, because the CRD does not exist yet. Capturing output covers both.
section() {
	local title="$1" out
	shift
	out=$("$@" 2>/dev/null)
	echo "=== $title ==="
	if [ -n "$out" ]; then printf '%s\n' "$out"; else echo "(none yet)"; fi
	echo
}

# NotReady until Cilium runs: Kubernetes will not call a node ready while
# nothing can give its pods an IP.
#
# The ZONE column surfaces `platform.local/zone`, which marks the worker
# reserved for cardholder data. The label is the only visible half of that
# reservation locally, so printing it is what lets the demo point at it.
section "nodes" kubectl get nodes -L platform.local/zone

# Empty until `make argocd`, then one per file in tenants/.
section "argo cd applications" kubectl -n argocd get applications

# Created by the tenant chart, which Argo CD renders, so these always appear
# after the Applications above and never before.
#
# The CDE column is the tenant's own `cde` flag. It pairs with the ZONE column
# on the nodes above: a tenant marked true here has its pods pinned to the
# worker marked cde there, by platform/admission/cde-node-pinning.yaml. The
# same flag also decides whether its NetworkPolicy grants internet egress.
section "tenant namespaces" kubectl get ns \
	-l platform.local/managed-by=platform -L platform.local/cde

# Wide for the NODE column, which is what makes the CDE pinning visible as it
# happens: a tenant marked cde above has every pod on the worker marked cde.
# Last on purpose, because wide output wraps on a narrow terminal and this is
# the section that can afford to.
section "pods" kubectl get pods -A -o wide
