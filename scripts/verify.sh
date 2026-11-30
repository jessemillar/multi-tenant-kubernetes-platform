#!/usr/bin/env bash
#
# Proves tenant isolation is actually enforced, rather than asserting it in a
# document.
#
# Most checks assert a denial. A platform's security properties are mostly
# things that must NOT be possible, so a test suite for one is mostly
# negative. A NetworkPolicy applied to a CNI that ignores NetworkPolicy looks
# identical to one being enforced, and over-broad RBAC looks identical to
# correct RBAC right up until something should have been denied and was not.
#
# These run under impersonation rather than a tenant login. `kubectl auth
# can-i --as` asks the API server to decide as if it were that user with those
# groups, exercising the same ClusterRole, the same RoleBinding and the same
# group matching, with no token involved.
#
# That is deliberate. A suite depending on an interactive login would hang in
# CI, hang mid-demo, and hang any time nobody had logged in within the token
# lifetime, which this platform deliberately keeps at fifteen minutes to
# satisfy PCI DSS 8.2.8. Authentication is covered separately: `make status`
# asserts the API server can reach the issuer, and the demo performs a real
# browser login. The identity strings below are exactly the ones a real token
# was observed to produce.
#
# Usage: scripts/verify.sh [tenant] [user-email]
#        scripts/verify.sh compycore mike@compycore.example

set -uo pipefail

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

TENANT="${1:-compycore}"
NAMESPACE="tenant-$TENANT"

# Prefixes match --oidc-username-prefix and --oidc-groups-prefix in the kind
# config, and the group naming in charts/tenant.
#
# The group is what actually decides the outcome, because the RoleBinding
# subject is a Group and no user is named anywhere in cluster state. The
# username is read from the realm anyway rather than constructed, so the
# output names a person who really exists instead of a plausible-looking
# fabrication.
AS_GROUP="oidc:tenant-$TENANT"

if [ -n "${2:-}" ]; then
	AS_USER="oidc:$2"
else
	realm_email=$(jq -r --arg g "/tenant-$TENANT" \
		'[.users[] | select(.groups[]? == $g) | .email][0] // empty' "$REALM_FILE" 2>/dev/null)
	[ -n "$realm_email" ] \
		|| die "No user in $REALM_FILE belongs to /tenant-$TENANT. Pass one explicitly."
	AS_USER="oidc:$realm_email"
fi

FAILED=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; FAILED=1; }

# can_i <yes|no> <description> <verb> <resource> [kubectl args...]
can_i() {
	local want="$1" desc="$2"
	shift 2
	local got
	got=$(kubectl auth can-i "$@" \
		--as="$AS_USER" --as-group="$AS_GROUP" --as-group="system:authenticated" \
		2>/dev/null)

	if [ "$got" = "$want" ]; then
		pass "$desc"
	else
		fail "$desc (expected '$want', got '${got:-error}')"
	fi
}

kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 \
	|| die "No namespace $NAMESPACE. Is tenant '$TENANT' onboarded?"

echo "Verifying isolation for tenant '$TENANT'"
echo "  impersonating $AS_USER"
echo "  in group      $AS_GROUP"
echo

echo "Permitted inside their own namespace"
can_i yes "list pods"                      list   pods            -n "$NAMESPACE"
can_i yes "create deployments"             create deployments     -n "$NAMESPACE"
can_i yes "manage their own secrets"       create secrets         -n "$NAMESPACE"
can_i yes "read their own networkpolicies" get    networkpolicies -n "$NAMESPACE"
can_i yes "read their own quota"           get    resourcequotas  -n "$NAMESPACE"
echo

echo "Denied in other namespaces (tenants reach only their own resources)"
can_i no "list pods in default"            list pods    -n default
can_i no "read secrets in kube-system"     get  secrets -n kube-system
can_i no "read the identity provider's secrets" get secrets -n keycloak
echo

echo "Denied cluster-scoped resources"
can_i no "create clusterrolebindings"      create clusterrolebindings
can_i no "create namespaces"               create namespaces
can_i no "list nodes"                      list   nodes
can_i no "create CRDs"                     create customresourcedefinitions
echo

echo "Denied the ability to dismantle their own isolation"
can_i no "delete their own networkpolicies" delete networkpolicies -n "$NAMESPACE"
can_i no "edit their own quota"             update resourcequotas  -n "$NAMESPACE"
can_i no "grant themselves more via RBAC"   create rolebindings    -n "$NAMESPACE"

# Subresources need --subresource. Writing `pods/exec` here would silently
# ask something else entirely: kubectl reads TYPE/NAME as a resource and a
# resource *name*, so `can-i create pods/exec` asks whether a pod may be
# created that happens to be called "exec", which is of course allowed. A
# denial check that passes for the wrong reason is worse than no check.
can_i no "exec into a running pod"   create pods --subresource=exec   -n "$NAMESPACE"
can_i no "attach to a running pod"   create pods --subresource=attach -n "$NAMESPACE"

# Denied for the same reason as exec. Of the three this is the one that
# looks harmless, which is why it gets its own check: exec and attach are
# obviously a shell and nobody grants them by accident, while port-forward
# reads like a debugging convenience and gets waved through. It is not one.
# Forwarding a database port to a laptop reaches exactly the data a shell
# would, from a machine outside the cardholder data environment.
can_i no "port-forward to a pod"     create pods --subresource=portforward -n "$NAMESPACE"
echo

# ---------------------------------------------------------------------------
# Network isolation
#
# The authorization checks above ask the API server a question. These send
# actual packets, because NetworkPolicy is enforced by the CNI and not by the
# API server. A policy applied to a CNI that ignores NetworkPolicy is accepted,
# stored, and displayed by kubectl exactly like one being enforced.
#
# Both pods have to satisfy the restricted Pod Security Standard themselves,
# which is why they run as a non-root user with capabilities dropped and serve
# on a port above 1024. If Pod Security were not actually enforcing, these
# would still work, so this is not a test of PSA, but it does mean the suite
# cannot accidentally depend on privileges a tenant does not have.
# ---------------------------------------------------------------------------

# The other tenant to send packets at.
#
# Discovered rather than hardcoded. A hardcoded default is the tenant under
# test some of the time, and naming the same tenant on both sides does not
# skip this test, it corrupts it: both server pods resolve to one pod in one
# namespace, the cross-namespace check then measures a pod reaching itself,
# and a perfectly healthy platform reports "globex reached globex across
# namespaces" and exits non-zero. A false alarm on the headline claim is
# worse than no check at all.
#
# Discovery follows the label the tenant chart applies, so onboarding a
# tenant is enough to make it eligible as a peer and there is no list to keep
# in step with tenants/.
if [ -n "${PEER:-}" ]; then
	[ "$PEER" != "$TENANT" ] \
		|| die "PEER and the tenant under test are both '$TENANT'. The cross-tenant
test needs two different tenants, and running it against one would
report a failure on a healthy platform rather than skipping."
else
	PEER=$(kubectl get namespaces -l platform.local/managed-by=platform \
		-o jsonpath='{range .items[*]}{.metadata.labels.platform\.local/tenant}{"\n"}{end}' \
		2>/dev/null | grep -vx "$TENANT" | grep -v '^$' | head -1)
fi
PEER_NAMESPACE="tenant-$PEER"
SERVER_POD=verify-server
CLIENT_POD=verify-client
HTTP_PORT=8080

cleanup_workloads() {
	kubectl -n "$PEER_NAMESPACE" delete pod "$SERVER_POD" --ignore-not-found --wait=false >/dev/null 2>&1
	kubectl -n "$NAMESPACE" delete pod "$SERVER_POD" --ignore-not-found --wait=false >/dev/null 2>&1
	kubectl -n "$NAMESPACE" delete pod "$CLIENT_POD" --ignore-not-found --wait=false >/dev/null 2>&1
}

# Block until a pod is actually gone, with a bounded timeout and a real error.
#
# cleanup_workloads deletes with --wait=false so the EXIT trap returns
# promptly. The same pod names are then recreated, and creating a pod whose
# predecessor is still terminating fails with "object is being deleted". This
# was a fixed sleep, which held on a fast laptop and would race on a slower
# one.
#
# `kubectl wait --for=delete` is the wrong tool here: it errors when the object
# is already absent, which is the normal case on a first run, so the `|| true`
# needed to tolerate that would swallow a genuine timeout too. The sleep below
# is a poll interval inside a bounded loop, not a guess at how long the delete
# takes.
await_gone() {
	local ns="$1" pod="$2" deadline=$((SECONDS + 60))
	while kubectl -n "$ns" get pod "$pod" >/dev/null 2>&1; do
		((SECONDS < deadline)) || die "pod/$pod in $ns still terminating after 60s"
		sleep 1
	done
}

# A pod that satisfies the restricted standard. busybox httpd serves /tmp on
# an unprivileged port, which is enough to answer a request.
test_pod() {
	local name="$1" ns="$2" cmd="$3"
	cat <<-EOF | kubectl apply -f - >/dev/null
	apiVersion: v1
	kind: Pod
	metadata:
	  name: $name
	  namespace: $ns
	  labels:
	    app: $name
	spec:
	  terminationGracePeriodSeconds: 1
	  securityContext:
	    runAsNonRoot: true
	    runAsUser: 1000
	    seccompProfile:
	      type: RuntimeDefault
	  containers:
	    - name: main
	      image: busybox:1.36
	      command: ["sh", "-c", "$cmd"]
	      securityContext:
	        allowPrivilegeEscalation: false
	        capabilities:
	          drop: ["ALL"]
	EOF
}

if [ -z "$PEER" ]; then
	# Skipped rather than failed: one tenant on the cluster is a legitimate
	# state, not a broken platform. Said loudly anyway, because this is the
	# claim the whole design rests on and a quiet skip reads like a pass.
	echo "Network isolation"
	echo "  SKIP  '$TENANT' is the only tenant, so there is nothing to be"
	echo "        isolated from. Cross-tenant enforcement is UNPROVEN until a"
	echo "        second tenant exists. Onboard one and re-run."
	echo
elif ! kubectl get namespace "$PEER_NAMESPACE" >/dev/null 2>&1; then
	echo "Network isolation"
	echo "  SKIP  no peer tenant '$PEER' to test against. Onboard one with:"
	echo "        make onboard TENANT=$PEER"
	echo
else
	echo "Network isolation (sending real packets, not asking the API server)"
	trap cleanup_workloads EXIT
	cleanup_workloads
	await_gone "$PEER_NAMESPACE" "$SERVER_POD"
	await_gone "$NAMESPACE"      "$SERVER_POD"
	await_gone "$NAMESPACE"      "$CLIENT_POD"

	SERVE="echo ok > /tmp/index.html && httpd -f -p $HTTP_PORT -h /tmp"
	test_pod "$SERVER_POD" "$PEER_NAMESPACE" "$SERVE"
	test_pod "$SERVER_POD" "$NAMESPACE"      "$SERVE"
	test_pod "$CLIENT_POD" "$NAMESPACE"      "sleep 3600"

	wait_ready() {
		kubectl -n "$1" wait --for=condition=Ready "pod/$2" --timeout=90s >/dev/null 2>&1
	}

	ready=true
	wait_ready "$PEER_NAMESPACE" "$SERVER_POD" || ready=false
	wait_ready "$NAMESPACE"      "$SERVER_POD" || ready=false
	wait_ready "$NAMESPACE"      "$CLIENT_POD" || ready=false

	if [ "$ready" != true ]; then
		fail "test workloads did not start. Pod Security or the quota may have rejected them."
	else
		PEER_IP=$(kubectl -n "$PEER_NAMESPACE" get pod "$SERVER_POD" -o jsonpath='{.status.podIP}')
		OWN_IP=$(kubectl  -n "$NAMESPACE"      get pod "$SERVER_POD" -o jsonpath='{.status.podIP}')

		reach() {
			kubectl -n "$NAMESPACE" exec "$CLIENT_POD" -- \
				wget -q -T 5 -O- "http://$1:$HTTP_PORT" >/dev/null 2>&1
		}

		# These two only mean something together. Blocked traffic alone would
		# also pass against a CNI that dropped everything, which would be a
		# broken platform rather than a secure one.

		# A short timeout matters: a denied connection hangs rather than being
		# refused, because the packet is dropped and nothing ever answers.
		if reach "$PEER_IP"; then
			fail "$TENANT reached $PEER across namespaces"
		else
			pass "$TENANT cannot reach $PEER"
		fi

		if reach "$OWN_IP"; then
			pass "$TENANT can still reach its own pods"
		else
			fail "$TENANT cannot reach its own pods, so the default-deny is blanket-blocking"
		fi
	fi
	echo
fi

if [ "$FAILED" -ne 0 ]; then
	echo "Isolation is NOT intact."
	exit 1
fi

echo "Isolation verified."
