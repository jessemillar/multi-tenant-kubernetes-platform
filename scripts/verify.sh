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
# lifetime, which this platform deliberately keeps at five minutes, inside the
# fifteen minute session idle timeout PCI DSS 8.2.8 asks for. Authentication
# is covered separately: `make status`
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
# The scale subresource is a separate grant, and it was missing until it was
# tested for. `kubectl scale` writes here rather than to the Deployment, so a
# tenant could edit `replicas` by hand and not scale their own workload.
can_i yes "scale their own deployments"    update deployments     -n "$NAMESPACE" --subresource=scale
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

# Pods for the node pinning section further down. Named here so
# cleanup_workloads can remove everything this script creates from one place.
# CDE_NS and GEN_NS are assigned in that section, which is below this
# function but runs before it: bash resolves these at call time.
PIN_POD=verify-pin
PIN_ESCAPE_POD=verify-pin-escape
PIN_TARGET_POD=verify-pin-target

cleanup_workloads() {
	kubectl -n "$PEER_NAMESPACE" delete pod "$SERVER_POD" --ignore-not-found --wait=false >/dev/null 2>&1
	kubectl -n "$NAMESPACE" delete pod "$SERVER_POD" --ignore-not-found --wait=false >/dev/null 2>&1
	kubectl -n "$NAMESPACE" delete pod "$CLIENT_POD" --ignore-not-found --wait=false >/dev/null 2>&1

	if [ -n "${CDE_NS:-}" ]; then
		kubectl -n "$CDE_NS" delete pod "$PIN_POD" "$PIN_ESCAPE_POD" \
			--ignore-not-found --wait=false >/dev/null 2>&1
	fi
	if [ -n "${GEN_NS:-}" ]; then
		kubectl -n "$GEN_NS" delete pod "$PIN_POD" "$PIN_TARGET_POD" \
			--ignore-not-found --wait=false >/dev/null 2>&1
	fi
	return 0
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
#
# The optional fourth argument is a single "key: value" nodeSelector entry,
# used by the node pinning section to ask for a specific node. Omitted, the
# pod carries no selector and the scheduler places it anywhere, which is what
# the network isolation section wants.
test_pod() {
	local name="$1" ns="$2" cmd="$3" selector="${4:-}"

	# Built as a separate string because a heredoc cannot omit a line. The
	# leading newline and two spaces are literal: <<- strips leading tabs
	# only, so spaces survive and the YAML indentation holds.
	local sel=""
	if [ -n "$selector" ]; then
		sel=$'\n  nodeSelector:\n    '"$selector"
	fi

	cat <<-EOF | kubectl apply -f - >/dev/null
	apiVersion: v1
	kind: Pod
	metadata:
	  name: $name
	  namespace: $ns
	  labels:
	    app: $name
	spec:$sel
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

# ---------------------------------------------------------------------------
# CDE node pinning
#
# Asserts that cardholder-data workloads run on the reserved node pool and
# that nothing else does. The label on the node pins CDE pods on, the taint
# keeps everyone else off, and platform/admission/cde-node-pinning.yaml
# attaches the nodeSelector and toleration that make the first half true.
#
# Scoped to the cluster rather than to the tenant under test, because both
# directions have to be measured in one run. Checking only the tenant named
# on the command line would prove the pin for a CDE tenant and prove nothing
# about whether anyone else is being swept onto the same node, which is the
# half that actually bounds PCI scope.
#
# Namespaces are discovered from the label the tenant chart renders from the
# tenant file's `cde` flag, so there is no list to keep in step with tenants/.
# ---------------------------------------------------------------------------

CDE_NS=$(kubectl get namespaces \
	-l platform.local/managed-by=platform,platform.local/cde=true \
	-o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
GEN_NS=$(kubectl get namespaces \
	-l platform.local/managed-by=platform,platform.local/cde=false \
	-o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

# The zone label on a node, read through jq so the key comes from config.env.
# A jsonpath expression would need the dots in the key escaped inline, which
# means spelling the key out here rather than reading it.
node_zone() {
	kubectl get node "$1" -o json 2>/dev/null \
		| jq -r --arg k "$CDE_NODE_LABEL_KEY" '.metadata.labels[$k] // ""'
}

# A node that is neither reserved nor otherwise tainted, used as the target a
# CDE pod is not allowed to reach. Selecting on "no taints" rather than on
# "not the control plane" also excludes the control plane, which carries one.
GEN_NODE=$(kubectl get nodes -o json 2>/dev/null | jq -r --arg k "$CDE_NODE_LABEL_KEY" '
	[ .items[]
	  | select(.metadata.labels[$k] == null)
	  | select((.spec.taints // []) | length == 0)
	  | .metadata.name ][0] // empty')

# Block until the scheduler assigns a node, printing it. Bounded, because a
# pod that never schedules is a result this section has to report rather than
# hang on.
await_scheduled() {
	local ns="$1" pod="$2" deadline=$((SECONDS + 90)) node
	while ((SECONDS < deadline)); do
		node=$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.spec.nodeName}' 2>/dev/null)
		if [ -n "$node" ]; then printf '%s' "$node"; return 0; fi
		sleep 1
	done
	return 1
}

# True when the scheduler has refused the pod *because of a taint*.
#
# Checking the reason matters more than checking that it stayed Pending. A pod
# is also Unschedulable when no node has enough CPU, so a cluster under load
# would report the taint as enforced while proving nothing about it. Returns
# as soon as the pod gets a node, which is the failure this is looking for.
unschedulable_by_taint() {
	local ns="$1" pod="$2" deadline=$((SECONDS + 45)) reason message
	while ((SECONDS < deadline)); do
		if [ -n "$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.spec.nodeName}' 2>/dev/null)" ]; then
			return 1
		fi
		reason=$(kubectl -n "$ns" get pod "$pod" \
			-o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}' 2>/dev/null)
		if [ "$reason" = "Unschedulable" ]; then
			message=$(kubectl -n "$ns" get pod "$pod" \
				-o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}' 2>/dev/null)
			case "$message" in
				*taint*) return 0 ;;
				*) PIN_WRONG_REASON="$message"; return 1 ;;
			esac
		fi
		sleep 1
	done
	return 1
}

echo "CDE node pinning (where pods actually landed, not what the policy says)"
if [ -z "$CDE_NS" ] || [ -z "$GEN_NS" ]; then
	# Loud, for the same reason the network section is. Both halves need a
	# tenant on each side of the boundary, and a quiet skip on a scope control
	# reads exactly like a pass.
	echo "  SKIP  needs one tenant with 'cde: true' and one with 'cde: false'."
	echo "        CDE scope reduction is UNPROVEN until both exist."
	echo
elif [ -z "$GEN_NODE" ]; then
	echo "  SKIP  no untainted non-CDE node, so there is no alternative"
	echo "        placement and the controls below would pass for free."
	echo
else
	trap cleanup_workloads EXIT
	cleanup_workloads
	await_gone "$CDE_NS" "$PIN_POD"
	await_gone "$CDE_NS" "$PIN_ESCAPE_POD"
	await_gone "$GEN_NS" "$PIN_POD"
	await_gone "$GEN_NS" "$PIN_TARGET_POD"

	PIN_WRONG_REASON=""
	IDLE="sleep 3600"

	# No selector. Whatever node this lands on is the platform's choice, not
	# the pod's.
	test_pod "$PIN_POD" "$CDE_NS" "$IDLE"

	# Asks by name for a node outside the reserved pool. The policy replaces
	# the whole nodeSelector, so the request is discarded rather than merged.
	test_pod "$PIN_ESCAPE_POD" "$CDE_NS" "$IDLE" "kubernetes.io/hostname: $GEN_NODE"

	# A non-CDE tenant asking for the reserved node by its zone label. Nothing
	# mutates this pod, so it keeps the selector and meets the taint.
	test_pod "$PIN_TARGET_POD" "$GEN_NS" "$IDLE" \
		"$CDE_NODE_LABEL_KEY: $CDE_NODE_LABEL_VALUE"

	# The control for the one above: same namespace, no selector.
	test_pod "$PIN_POD" "$GEN_NS" "$IDLE"

	if cde_node=$(await_scheduled "$CDE_NS" "$PIN_POD"); then
		if [ "$(node_zone "$cde_node")" = "$CDE_NODE_LABEL_VALUE" ]; then
			pass "$CDE_NS is pinned to the reserved pool (landed on $cde_node)"
		else
			fail "$CDE_NS landed on $cde_node, which is not in the reserved pool"
		fi
	else
		fail "$CDE_NS pod never scheduled, so the pinning cannot be measured"
	fi

	if escape_node=$(await_scheduled "$CDE_NS" "$PIN_ESCAPE_POD"); then
		if [ "$(node_zone "$escape_node")" = "$CDE_NODE_LABEL_VALUE" ]; then
			pass "$CDE_NS cannot opt out by naming another node"
		else
			fail "$CDE_NS escaped the reserved pool onto $escape_node"
		fi
	else
		fail "$CDE_NS escape pod never scheduled, so the override is unproven"
	fi

	if unschedulable_by_taint "$GEN_NS" "$PIN_TARGET_POD"; then
		pass "$GEN_NS is kept off the reserved pool by the taint"
	elif [ -n "$PIN_WRONG_REASON" ]; then
		fail "$GEN_NS was refused, but not by the taint: $PIN_WRONG_REASON"
	else
		fail "$GEN_NS scheduled onto the reserved pool, so it is not reserved"
	fi

	# Without this the check above passes against a cluster where nothing can
	# schedule at all, which is a broken platform rather than a reserved one.
	if gen_node=$(await_scheduled "$GEN_NS" "$PIN_POD"); then
		if [ -z "$(node_zone "$gen_node")" ]; then
			pass "$GEN_NS still schedules normally (landed on $gen_node)"
		else
			fail "$GEN_NS landed on reserved node $gen_node"
		fi
	else
		fail "$GEN_NS cannot schedule anywhere, so the denial above proves nothing"
	fi
	echo
fi

if [ "$FAILED" -ne 0 ]; then
	echo "Isolation is NOT intact."
	exit 1
fi

echo "Isolation verified."
