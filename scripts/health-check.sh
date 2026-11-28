#!/usr/bin/env bash
#
# Checks that the platform is up and wired together correctly.
#
# This asserts rather than reports. Each check prints PASS or FAIL and the
# script exits non-zero if anything failed, so it is usable as a gate in a
# script and not only as something to read.
#
# Distinct from `make verify`, which tests that tenant isolation is actually
# enforced. This one answers the narrower question of whether the platform
# itself is healthy.

set -uo pipefail

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

FAILED=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; FAILED=1; }

check_cluster() {
	if kubectl cluster-info >/dev/null 2>&1; then
		pass "API server reachable"
	else
		fail "API server unreachable. Is the cluster up? Try 'make up'."
		# Nothing else can be checked without an API server.
		exit 1
	fi
}

check_nodes() {
	local total ready
	total=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
	ready=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready"' | wc -l)

	if [ "$total" -gt 0 ] && [ "$total" -eq "$ready" ]; then
		pass "nodes Ready ($ready/$total)"
	else
		fail "nodes Ready ($ready/$total). Without a CNI nodes stay NotReady."
	fi
}

check_cilium() {
	local desired ready
	desired=$(kubectl -n kube-system get daemonset cilium -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null)
	ready=$(kubectl -n kube-system get daemonset cilium -o jsonpath='{.status.numberReady}' 2>/dev/null)

	if [ -n "$desired" ] && [ "$desired" = "$ready" ]; then
		pass "Cilium ready ($ready/$desired)"
	else
		fail "Cilium ready (${ready:-0}/${desired:-?}). NetworkPolicy is not enforced without it."
	fi
}

check_keycloak() {
	local ready
	ready=$(kubectl -n keycloak get deployment keycloak -o jsonpath='{.status.readyReplicas}' 2>/dev/null)

	if [ "${ready:-0}" -ge 1 ] 2>/dev/null; then
		pass "Keycloak running"
	else
		fail "Keycloak not ready"
	fi
}

check_host_alias() {
	# Without this the API server cannot resolve the issuer and every login
	# fails, while the cluster otherwise looks perfectly healthy.
	local alias_ip
	alias_ip=$(kubectl -n kube-system get pod "kube-apiserver-$CONTROL_PLANE" \
		-o jsonpath="{.spec.hostAliases[?(@.ip=='$KEYCLOAK_CLUSTER_IP')].ip}" 2>/dev/null)

	if [ "$alias_ip" = "$KEYCLOAK_CLUSTER_IP" ]; then
		pass "API server hostAlias for $KEYCLOAK_HOSTNAME"
	else
		fail "API server has no hostAlias for $KEYCLOAK_HOSTNAME. Check platform/kind/patches/."
	fi
}

check_issuer() {
	local reported
	reported=$(curl -sS --max-time 10 --cacert "$CERT_DIR/ca.crt" \
		"$ISSUER/.well-known/openid-configuration" 2>/dev/null | jq -r '.issuer // empty')

	if [ -z "$reported" ]; then
		fail "issuer discovery document unreachable at $ISSUER"
	elif [ "$reported" != "$ISSUER" ]; then
		# A mismatch here means every token is rejected, because the API
		# server compares the issuer byte for byte.
		fail "issuer mismatch: expected '$ISSUER', got '$reported'"
	else
		pass "issuer reachable and matches"
	fi
}

check_oidc_errors() {
	# The API server starts before Keycloak exists and retries the key fetch
	# in the background, logging a failure each time. Those errors are
	# expected and stop on their own, so counting them over a fixed window
	# failed on every freshly built cluster, which is exactly when someone
	# runs this.
	#
	# Measuring from the moment Keycloak reported Ready removes the startup
	# noise without inventing a tolerance. Observed on every build so far:
	# the final failure precedes Ready, because the readiness probe and the
	# OIDC endpoint are the same server, so by the time it reports ready it
	# is already answering. Any error after that point is a real one.
	local ready_at count
	ready_at=$(kubectl -n keycloak get pod -l app=keycloak \
		--field-selector=status.phase=Running \
		-o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].lastTransitionTime}' 2>/dev/null)

	if [ -z "$ready_at" ]; then
		fail "cannot determine when Keycloak became ready"
		return
	fi

	count=$(kubectl -n kube-system logs "kube-apiserver-$CONTROL_PLANE" \
		--since-time="$ready_at" 2>/dev/null | grep -ci 'oidc authenticator')

	if [ "${count:-0}" -eq 0 ]; then
		pass "no API server OIDC errors since Keycloak became ready"
	else
		fail "$count API server OIDC errors since Keycloak became ready at $ready_at"
	fi
}

echo "Platform health"
echo
check_cluster
check_nodes
check_cilium
check_keycloak
check_host_alias
check_issuer
check_oidc_errors
echo

if [ "$FAILED" -ne 0 ]; then
	echo "Platform is NOT healthy."
	exit 1
fi

echo "Platform is healthy."
