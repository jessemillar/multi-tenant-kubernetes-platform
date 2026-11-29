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
	# A second version measured from the moment Keycloak reported Ready, and
	# failed a perfectly healthy cluster. It assumed the last failure must
	# precede Ready, on the grounds that the readiness probe and the OIDC
	# endpoint are the same
	# server. They are not the same *path*. The API server reaches Keycloak
	# through a ClusterIP Service, and the endpoint is not programmed into
	# the datapath at the instant the pod flips to Ready. A retry landing in
	# that gap logs "connection refused" a second after Ready and means
	# nothing. Observed on a clean build: Ready at 23:05:58, final error at
	# 23:05:59.
	#
	# So the question is not whether errors ever appeared, it is whether they
	# are still appearing. That is a window rather than a start point, and
	# the window is defined alongside oidc_error_count in common.sh so that
	# install-keycloak.sh, which waits on the same condition, cannot end up
	# asking a subtly different question.
	#
	# No waiting happens here. install-keycloak.sh does not return until the
	# API server has stopped logging these, so by the time anyone runs this
	# check the window is already quiet on a healthy platform. A health check
	# should report state, not wait for it to settle.
	local recent
	recent=$(oidc_error_count)

	if [ "${recent:-0}" -eq 0 ]; then
		pass "no recent API server OIDC errors"
	else
		fail "API server cannot reach the issuer ($recent errors in the last 40s)"
	fi
}

check_argocd() {
	local ready
	ready=$(kubectl -n argocd get deployment argocd-applicationset-controller \
		-o jsonpath='{.status.readyReplicas}' 2>/dev/null)

	if [ "${ready:-0}" -ge 1 ]; then
		pass "Argo CD ApplicationSet controller running"
	else
		fail "Argo CD ApplicationSet controller not ready. No tenant is reconciled without it."
	fi
}

check_tenant_repo() {
	# The failure this check exists for: TENANT_REPO_URL points somewhere
	# Argo CD cannot reach. Nothing else notices. The cluster is healthy,
	# Argo CD is running, there are simply no tenants, and no error appears
	# anywhere. A reviewer would get an empty platform that looks fine.
	#
	# Testing the URL from here would prove the wrong thing. This script runs
	# on the host, which resolves names and reaches networks the cluster does
	# not, so a clone succeeding here says nothing about whether Argo CD's
	# repo-server can do the same. Assert against what Argo CD actually
	# produced instead.
	#
	# One Application per file in tenants/ is the observable consequence of
	# a working clone. Zero means the generator produced nothing, which is
	# an unreachable repo, a wrong revision, or a glob matching no files.
	local expected actual errored message
	expected=$(tenant_file_count)

	errored=$(kubectl -n argocd get applicationset tenants \
		-o jsonpath='{.status.conditions[?(@.type=="ErrorOccurred")].status}' 2>/dev/null)
	message=$(kubectl -n argocd get applicationset tenants \
		-o jsonpath='{.status.conditions[?(@.type=="ErrorOccurred")].message}' 2>/dev/null)

	if [ "$errored" = "True" ]; then
		fail "ApplicationSet error: ${message:-unknown}"
		return
	fi

	actual=$(tenant_app_count)

	if [ "$expected" -gt 0 ] && [ "$expected" -eq "$actual" ]; then
		pass "Argo CD generated $actual tenant Applications from the configured repo"
	else
		fail "Argo CD generated $actual Applications, expected $expected from tenants/.
        Is TENANT_REPO_URL reachable from inside the cluster, and pushed?
        $TENANT_REPO_URL @ $TENANT_REPO_REVISION"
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
check_argocd
check_tenant_repo
echo

if [ "$FAILED" -ne 0 ]; then
	echo "Platform is NOT healthy."
	exit 1
fi

echo "Platform is healthy."
